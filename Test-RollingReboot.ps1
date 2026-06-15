#Requires -Version 5.1
<#
.SYNOPSIS
    Integration smoke test for Invoke-RollingReboot.ps1 against a vcsim
    (govmomi vCenter simulator) instance. No real vCenter or hardware needed.

.DESCRIPTION
    Stands up vcsim with two non-vSAN clusters, then exercises the parts of the
    orchestrator that a simulator CAN cover and asserts on the journaled state:

      1. WhatIf happy path  - host->cluster grouping, host-subset selection,
                              parallel clusters, state/HTML output, summary.
      2. Resume idempotency - a second -Resume run skips already-Done hosts.
      3. Fail-fast / halt   - a non-WhatIf run. vcsim cannot evacuate VMs
                              (no DRS) nor reboot a host (no RebootHost_Task),
                              so the evacuation fails; we assert the host is
                              marked Failed and the cluster Halted in seconds,
                              not left hanging - i.e. the worker fail-fast +
                              launcher resilience behave correctly.

    NOT covered (vcsim has no such APIs): real reboots, vSAN resync/health, and
    the vSAN MM pre-check. Those need a nested lab.

.PARAMETER VcsimExe
    Path to vcsim.exe. Default: $env:USERPROFILE\tools\vcsim\vcsim.exe
    Get it from https://github.com/vmware/govmomi/releases (vcsim_Windows_x86_64.zip).

.PARAMETER Port
    Port for vcsim to listen on (default 8989).

.EXAMPLE
    .\Test-RollingReboot.ps1
#>
[CmdletBinding()]
param(
    [string] $VcsimExe   = (Join-Path $env:USERPROFILE 'tools\vcsim\vcsim.exe'),
    [int]    $Port       = 8989,
    [string] $ScriptPath = (Join-Path $PSScriptRoot 'Invoke-RollingReboot.ps1')
)

$ErrorActionPreference = 'Stop'

# ----- tiny assertion harness -----
$script:Results = New-Object System.Collections.Generic.List[object]
function Assert ([string]$Name, [bool]$Condition, [string]$Detail = '') {
    $script:Results.Add([pscustomobject]@{ Name = $Name; Pass = $Condition; Detail = $Detail })
    $tag = if ($Condition) { 'PASS' } else { 'FAIL' }
    $col = if ($Condition) { 'Green' } else { 'Red' }
    Write-Host ("  [{0}] {1}{2}" -f $tag, $Name, $(if ($Detail) { " - $Detail" } else { '' })) -ForegroundColor $col
}

function Read-RunState ([string]$WorkDir) {
    $f = Get-ChildItem (Join-Path $WorkDir 'state') -Filter 'state_*.json' |
         Sort-Object LastWriteTime -Descending | Select-Object -First 1
    Get-Content -Raw $f.FullName | ConvertFrom-Json
}
function Get-HostStatus ($State, [string]$Cluster, [string]$VMHost) {
    $State.Clusters.$Cluster.Hosts.$VMHost.Status
}

if (-not (Test-Path $VcsimExe))   { throw "vcsim.exe not found at $VcsimExe" }
if (-not (Test-Path $ScriptPath)) { throw "Script under test not found at $ScriptPath" }

$cred = [pscredential]::new('user', (ConvertTo-SecureString 'pass' -AsPlainText -Force))
$vcsim = $null
$vcsim2 = $null
$work  = Join-Path $env:TEMP ("rrtest_" + (Get-Random))

try {
    # ----- start vcsim: 2 clusters x 3 hosts, 2 VMs -----
    Write-Host "Starting vcsim on 127.0.0.1:$Port ..." -ForegroundColor Cyan
    $vcsim = Start-Process -FilePath $VcsimExe `
        -ArgumentList '-l',"127.0.0.1:$Port",'-dc','1','-cluster','2','-host','3','-vm','2' `
        -WindowStyle Hidden -PassThru
    $deadline = (Get-Date).AddSeconds(30)
    do {
        Start-Sleep -Milliseconds 500
        try { $up = (Invoke-WebRequest "https://127.0.0.1:$Port/about" -SkipCertificateCheck -TimeoutSec 5).StatusCode -eq 200 }
        catch { $up = $false }
    } while (-not $up -and (Get-Date) -lt $deadline)
    if (-not $up) { throw "vcsim did not become reachable on port $Port" }

    # ----- discover inventory (real vcsim host names) -----
    Import-Module VMware.VimAutomation.Core -ErrorAction Stop
    Set-PowerCLIConfiguration -InvalidCertificateAction Ignore -Confirm:$false -Scope Session | Out-Null
    $vi = Connect-VIServer -Server 127.0.0.1 -Port $Port -Credential $cred
    $clusters = Get-Cluster | Sort-Object Name
    $c0 = $clusters[0]; $c1 = $clusters[1]
    $c0Hosts = ($c0 | Get-VMHost | Sort-Object Name).Name
    $c1Hosts = ($c1 | Get-VMHost | Sort-Object Name).Name
    Disconnect-VIServer -Server $vi -Confirm:$false
    Write-Host "Inventory: $($c0.Name) [$($c0Hosts.Count) hosts], $($c1.Name) [$($c1Hosts.Count) hosts]" -ForegroundColor Cyan

    # Pick a subset: first 2 hosts of cluster0, first host of cluster1.
    $pick = @($c0Hosts[0], $c0Hosts[1], $c1Hosts[0])

    # State is keyed by "vCenter / cluster". host -> state-key lookup for asserts.
    $vc = '127.0.0.1'
    $hostCluster = @{}
    foreach ($hn in $c0Hosts) { $hostCluster[$hn] = "$vc / $($c0.Name)" }
    foreach ($hn in $c1Hosts) { $hostCluster[$hn] = "$vc / $($c1.Name)" }

    $common = @{ vCenter = $vc; Port = $Port; Credential = $cred; WorkDir = $work }

    # ===== TEST 1: WhatIf happy path =====
    Write-Host "`n[TEST 1] WhatIf happy path" -ForegroundColor Yellow
    & $ScriptPath @common -VMHosts $pick -WhatIfMode *>&1 | Out-Null
    $s1 = Read-RunState $work
    $names = $s1.Clusters.PSObject.Properties.Name
    Assert 'grouped into 2 clusters'        ($names.Count -eq 2) "got $($names.Count)"
    Assert 'cluster0 has exactly 2 hosts'   ($s1.Clusters."$vc / $($c0.Name)".Hosts.PSObject.Properties.Name.Count -eq 2)
    Assert 'cluster1 has exactly 1 host'    ($s1.Clusters."$vc / $($c1.Name)".Hosts.PSObject.Properties.Name.Count -eq 1)
    Assert 'unlisted host3 excluded'        (-not $s1.Clusters."$vc / $($c0.Name)".Hosts.PSObject.Properties.Name.Contains($c0Hosts[2]))
    Assert 'all picked hosts Done'          (@($pick | Where-Object { (Get-HostStatus $s1 $hostCluster[$_] $_) -eq 'Done' }).Count -eq 3)
    Assert 'both clusters Complete'         ((@($names | Where-Object { $s1.Clusters.$_.Status -eq 'Complete' }).Count) -eq 2)
    $html = Join-Path $work 'report\status.html'
    Assert 'status.html generated'          (Test-Path $html)
    Assert 'html names both clusters'       ((Get-Content -Raw $html) -match [regex]::Escape($c0.Name) -and (Get-Content -Raw $html) -match [regex]::Escape($c1.Name))

    # ===== TEST 2: Resume idempotency =====
    Write-Host "`n[TEST 2] Resume idempotency" -ForegroundColor Yellow
    & $ScriptPath @common -VMHosts $pick -Resume *>&1 | Out-Null
    $s2 = Read-RunState $work
    Assert 'all hosts still Done after resume' (@($pick | Where-Object { (Get-HostStatus $s2 $hostCluster[$_] $_) -eq 'Done' }).Count -eq 3)
    Assert 'no cluster Halted after resume'     ((@($s2.Clusters.PSObject.Properties.Name | Where-Object { $s2.Clusters.$_.Status -eq 'Halted' }).Count) -eq 0)

    # ===== TEST 3: Fail-fast / halt (non-WhatIf; vcsim cannot evacuate) =====
    Write-Host "`n[TEST 3] Fail-fast on cmdlet error" -ForegroundColor Yellow
    $work3 = Join-Path $env:TEMP ("rrtest_" + (Get-Random))
    $sw = [Diagnostics.Stopwatch]::StartNew()
    & $ScriptPath -vCenter '127.0.0.1' -Port $Port -Credential $cred -WorkDir $work3 -VMHosts $c1Hosts[1] *>&1 | Out-Null
    $sw.Stop()
    $s3 = Read-RunState $work3
    Assert 'failed host marked Failed'  ((Get-HostStatus $s3 "$vc / $($c1.Name)" $c1Hosts[1]) -eq 'Failed')
    Assert 'cluster marked Halted'      ($s3.Clusters."$vc / $($c1.Name)".Status -eq 'Halted')
    Assert 'failed fast (<5 min)'       ($sw.Elapsed.TotalMinutes -lt 5) ("took $([int]$sw.Elapsed.TotalSeconds)s")
    Remove-Item $work3 -Recurse -Force -ErrorAction SilentlyContinue

    # ===== TEST 4: multi-vCenter resolution =====
    Write-Host "`n[TEST 4] Multi-vCenter" -ForegroundColor Yellow
    # Second vcsim on 127.0.0.2 with an asymmetric topology (3 clusters x 2
    # hosts) so some hosts are unique to each vCenter.
    $vcsim2 = Start-Process -FilePath $VcsimExe `
        -ArgumentList '-l',"127.0.0.2:$Port",'-dc','1','-cluster','3','-host','2','-vm','2' `
        -WindowStyle Hidden -PassThru
    $deadline = (Get-Date).AddSeconds(30)
    do {
        Start-Sleep -Milliseconds 500
        try { $up2 = (Invoke-WebRequest "https://127.0.0.2:$Port/about" -SkipCertificateCheck -TimeoutSec 5).StatusCode -eq 200 }
        catch { $up2 = $false }
    } while (-not $up2 -and (Get-Date) -lt $deadline)
    if (-not $up2) { throw "second vcsim not reachable on 127.0.0.2:$Port" }

    $vc1Only = $c0Hosts[2]      # vc1 cluster0 H2 (vc2 cluster0 only has H0,H1)
    $vc2Only = 'DC0_C2_H0'      # vc2 has a 3rd cluster; vc1 does not
    $work4 = Join-Path $env:TEMP ("rrtest_" + (Get-Random))
    & $ScriptPath -vCenter 127.0.0.1,127.0.0.2 -Port $Port -Credential $cred -WorkDir $work4 `
        -VMHosts $vc1Only,$vc2Only -WhatIfMode *>&1 | Out-Null
    $s4 = Read-RunState $work4
    Assert 'two vCenters recorded'       ((@($s4.vCenters)).Count -eq 2)
    Assert 'host routed to vc1 cluster'  ((Get-HostStatus $s4 "127.0.0.1 / $($c0.Name)" $vc1Only) -eq 'Done')
    Assert 'host routed to vc2 cluster'  ((Get-HostStatus $s4 '127.0.0.2 / DC0_C2' $vc2Only) -eq 'Done')

    # A host present on both vCenters must be rejected as ambiguous.
    $work5 = Join-Path $env:TEMP ("rrtest_" + (Get-Random))
    $amb = $false
    try {
        & $ScriptPath -vCenter 127.0.0.1,127.0.0.2 -Port $Port -Credential $cred -WorkDir $work5 `
            -VMHosts $c0Hosts[0] -WhatIfMode *>&1 | Out-Null
    } catch { $amb = ($_.Exception.Message -match 'ambiguous') }
    Assert 'ambiguous host rejected'     $amb
    Remove-Item $work4, $work5 -Recurse -Force -ErrorAction SilentlyContinue

    # ===== TEST 5: input file (CSV) with per-host vCenter, no -vCenter/-VMHosts =====
    Write-Host "`n[TEST 5] Input file (CSV)" -ForegroundColor Yellow
    $csv = Join-Path $env:TEMP ("rrhosts_" + (Get-Random) + ".csv")
    "VMHost,vCenter`n$vc1Only,127.0.0.1`n$vc2Only,127.0.0.2" | Set-Content -Path $csv -Encoding UTF8
    $work6 = Join-Path $env:TEMP ("rrtest_" + (Get-Random))
    & $ScriptPath -InputFile $csv -Port $Port -Credential $cred -WorkDir $work6 -WhatIfMode *>&1 | Out-Null
    $s6 = Read-RunState $work6
    Assert 'csv: two vCenters from file'  ((@($s6.vCenters)).Count -eq 2)
    Assert 'csv: host pinned to vc1'      ((Get-HostStatus $s6 "127.0.0.1 / $($c0.Name)" $vc1Only) -eq 'Done')
    Assert 'csv: host pinned to vc2'      ((Get-HostStatus $s6 '127.0.0.2 / DC0_C2' $vc2Only) -eq 'Done')
    Remove-Item $csv, $work6 -Recurse -Force -ErrorAction SilentlyContinue

    # ===== TEST 6: iDRAC gate - vcsim has no BMC, so the host is Skipped (not rebooted) =====
    Write-Host "`n[TEST 6] iDRAC gate (skip when iDRAC unreachable)" -ForegroundColor Yellow
    $idr   = [pscredential]::new('root', (ConvertTo-SecureString 'calvin' -AsPlainText -Force))
    $work7 = Join-Path $env:TEMP ("rrtest_" + (Get-Random))
    & $ScriptPath -vCenter $vc -Port $Port -Credential $cred -VMHosts $c0Hosts[0] `
        -RebootOnlyIfStaged -IdracCredential $idr -WhatIfMode -WorkDir $work7 *>&1 | Out-Null
    $s7 = Read-RunState $work7
    $h7 = $s7.Clusters."$vc / $($c0.Name)".Hosts.$($c0Hosts[0])
    Assert 'idrac gate: host skipped'     ($h7.Status -eq 'Skipped')
    Assert 'idrac gate: not rebooted'     ($h7.Status -ne 'Done')
    Assert 'idrac gate: firewall hint'    ([string]$h7.Message -match 'jump box|firewall')
    Remove-Item $work7 -Recurse -Force -ErrorAction SilentlyContinue

    # ===== TEST 7: grouped JSON input (vCenter listed once per group) =====
    Write-Host "`n[TEST 7] Grouped JSON input" -ForegroundColor Yellow
    $gjson = Join-Path $env:TEMP ("rrgrp_" + (Get-Random) + ".json")
    "[ { ""vCenter"": ""127.0.0.1"", ""VMHosts"": [""$vc1Only""] }, { ""vCenter"": ""127.0.0.2"", ""VMHosts"": [""$vc2Only""] } ]" |
        Set-Content -Path $gjson -Encoding UTF8
    $work8 = Join-Path $env:TEMP ("rrtest_" + (Get-Random))
    & $ScriptPath -InputFile $gjson -Port $Port -Credential $cred -WorkDir $work8 -WhatIfMode *>&1 | Out-Null
    $s8 = Read-RunState $work8
    Assert 'grouped json: two vCenters'   ((@($s8.vCenters)).Count -eq 2)
    Assert 'grouped json: vc1 host done'  ((Get-HostStatus $s8 "127.0.0.1 / $($c0.Name)" $vc1Only) -eq 'Done')
    Assert 'grouped json: vc2 host done'  ((Get-HostStatus $s8 '127.0.0.2 / DC0_C2' $vc2Only) -eq 'Done')
    Remove-Item $gjson, $work8 -Recurse -Force -ErrorAction SilentlyContinue
}
finally {
    if ($vcsim  -and -not $vcsim.HasExited)  { $vcsim.Kill() }
    if ($vcsim2 -and -not $vcsim2.HasExited) { $vcsim2.Kill() }
    Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
}

# ----- summary -----
$pass = @($script:Results | Where-Object Pass).Count
$total = $script:Results.Count
Write-Host ("`n========== {0}/{1} assertions passed ==========" -f $pass, $total) `
    -ForegroundColor $(if ($pass -eq $total) { 'Green' } else { 'Red' })
if ($pass -ne $total) {
    $script:Results | Where-Object { -not $_.Pass } | ForEach-Object { Write-Host "  FAILED: $($_.Name)" -ForegroundColor Red }
    exit 1
}
