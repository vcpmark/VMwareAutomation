#Requires -Version 5.1
<#
.SYNOPSIS
    Safe, vSAN-aware rolling reboot of ESXi hosts across one or more clusters.

.DESCRIPTION
    Reboots a set of ESXi hosts in a controlled rolling fashion: one host at a
    time within any given cluster, with clusters processed in parallel. You
    pass a flat list of hostnames; the script resolves each to its parent
    cluster, groups them, and reboots only the hosts you listed - every other
    host in a cluster is left untouched.

    For each host it evacuates the host into maintenance mode, reboots it,
    waits for it to come back (confirmed by the boot time advancing, not just
    by reconnecting), exits maintenance mode, and runs post-reboot health
    checks before moving to the next host. On vSAN clusters this is gated by a
    data-migration pre-check (the vSAN "what if") and by resync- and
    cluster-health checks between hosts; non-vSAN clusters skip the vSAN gates.
    Any failure - a gate, a reboot timeout, or an unexpected error - halts only
    the affected cluster; the other clusters carry on.

    Runs are idempotent and restartable. State is journaled to JSON per run, so
    -Resume continues a stopped run: hosts already finished are skipped, and a
    host caught mid-reboot is validated rather than rebooted again (boot times
    are compared in UTC against the run's start). Cluster fan-out is bounded by
    -MaxParallelClusters.

    Progress is reported live while the run proceeds:
      - A self-refreshing HTML page at <WorkDir>\report\status.html. Pass
        -OpenStatus to launch it straight in your default browser (no web
        server needed -- it auto-refreshes from the file in place), or open
        it manually / from a share.
      - Optionally a Microsoft 365 Excel workbook via the Graph API
        (-PushToM365): run metadata, the invocation and resume commands, and a
        per-host table with boot time and uptime, updated in place (only the
        rows that changed) as the run advances.

.PARAMETER vCenter
    One or more vCenter Server FQDNs/IPs (vCenter 7 or 8). With several, each
    host in -VMHosts is auto-matched to whichever vCenter owns it; a hostname
    found on more than one vCenter is rejected as ambiguous. A single
    -Credential and -Port apply to every vCenter (per-vCenter creds/ports are
    not supported - use the same SSO/credential, or run them separately).

.PARAMETER VMHosts
    Flat list of ESXi hostnames to reboot. Each is resolved to its vCenter and
    parent cluster and grouped: one job per (vCenter, cluster), one host at a
    time within each, all groups in parallel. Hosts in a cluster that are not
    listed stay untouched. May be combined with, or replaced by, -InputFile.

.PARAMETER InputFile
    Optional .csv or .json file listing the hosts (instead of, or in addition
    to, -VMHosts), with an optional vCenter.
      CSV : a 'VMHost' column (required; 'Host'/'Name' also accepted) and an
            optional 'vCenter' column per row.
      JSON: list a vCenter once per group of hosts -
              [ { "vCenter": "vc1.lab.local", "VMHosts": ["esx01","esx02"] },
                { "vCenter": "vc2.lab.local", "VMHosts": ["esx10"] } ]
            Also accepted: an object map { "vc1.lab.local": ["esx01","esx02"] };
            a flat array of hostname strings; and per-host objects
            { "VMHost": "...", "vCenter": "..." }.
    A host's own vCenter (if given) overrides its group's; a host with no
    vCenter is auto-resolved across all connected vCenters. The set of vCenters
    connected is the union of -vCenter and any vCenter named in the file.

.PARAMETER Credential
    vCenter credential. Supply for non-interactive / automated runs and for
    endpoints without AD/IWA. If omitted, the script uses Windows SSPI
    passthrough and falls back to an interactive prompt.

.PARAMETER Port
    vCenter port (default 443). Set for endpoints not on 443 (e.g. a vcsim
    test rig on 8989). Applied to the launcher and every worker connection.

.PARAMETER Resume
    Resume the most recent run (or the run given by -RunId). Hosts already
    finished are skipped; a host caught mid-reboot is validated, not re-rebooted.

.PARAMETER RunId
    Identifier for the run. Defaults to a timestamp. Use with -Resume to
    target a specific prior run.

.PARAMETER RebootTimeoutMin
    Minutes to wait for a host to power-cycle and reconnect in maintenance mode
    before failing it (default 30). Completion is confirmed by the host's boot
    time advancing, so a staged BIOS update that extends POST is tolerated.

.PARAMETER ResyncTimeoutMin
    Minutes to wait for vSAN resync to drain to zero at each gate before failing
    the host (default 60). Ignored on non-vSAN clusters.

.PARAMETER VsanMigrationMode
    vSAN data evacuation mode used when entering maintenance mode:
    EnsureAccessibility (default), Full, or NoDataMigration. Matches the
    PowerCLI VsanDataMigrationMode enum.

.PARAMETER StrictPrecheck
    Require a green vSAN data-migration pre-check. By default a non-green result
    is tolerated as long as no objects would become inaccessible (expected
    under EnsureAccessibility); -StrictPrecheck fails the host instead.

.PARAMETER FailOnYellow
    Treat a yellow vSAN health group as a failure at the post-reboot gate. By
    default only red is fatal.

.PARAMETER WhatIfMode
    Dry run: evaluate the gates and log what would happen, but never enter
    maintenance mode or reboot anything. Each host is marked done (simulated).

.PARAMETER OpenStatus
    Launch the live status page (<WorkDir>\report\status.html) directly in your
    default browser when the run starts. The page is opened as a local file and
    auto-refreshes itself -- no web server or Python is involved. Safe to use
    with -WhatIfMode.

.PARAMETER MaxParallelClusters
    Maximum cluster jobs to run at once (default 8). Extra clusters queue and
    start as running jobs finish. Each job is its own process with a PowerCLI
    import and vCenter session, so this caps load on the jump box and vCenter.
    Hosts within a cluster always run one at a time regardless of this value.

.PARAMETER AllClustersAtOnce
    Run every cluster concurrently, with no throttle - use this when you don't
    know (or don't want to pick) a parallelism number. Overrides
    -MaxParallelClusters by setting the effective limit to the cluster count.
    Each cluster is still one process + vCenter session, so only use it when the
    jump box and vCenter(s) can comfortably handle that many at once.

.PARAMETER RebootOnlyIfStaged
    The Dell/iDRAC staged-config check. Gate each reboot on the host's iDRAC:
    only reboot a host if its iDRAC has a staged BIOS change or a scheduled
    (pending-reboot) job. The host's iDRAC IP is discovered via ESXCLI (hardware
    ipmi bmc), then queried over Redfish. A host with nothing staged - or whose
    iDRAC can't be reached - is marked Skipped and left running. The
    current/staged system profile and pending state are recorded on each host.
    You are prompted for the iDRAC credentials. With -WhatIfMode this is a
    read-only preview: it still queries each iDRAC and reports what is staged,
    but reboots nothing. Aliases: -CheckIdracStaged, -DellStagedCheck, -IdracCheck.

.PARAMETER IdracCredential
    iDRAC credential for the Redfish query when -RebootOnlyIfStaged is set
    (separate from the vCenter -Credential), used for all iDRACs. Normally you
    do NOT pass this - the script prompts for the iDRAC username and password so
    they never appear on the command line or in shell history. Supply a
    [pscredential] object only for unattended automation; never a plaintext
    password. (No credential is ever written to the state file, logs, or any
    file.)

.PARAMETER IdracPort
    iDRAC HTTPS/Redfish port (default 443).

.PARAMETER WorkDir
    Root directory for this run's state, logs, and report (default
    .\RollingReboot). Created if it does not exist.

.PARAMETER PushToM365
    Also publish status to an Excel workbook in M365 as the run progresses.
    Best-effort: it detects M365 access up front; if sign-in fails (no M365 / no
    access / cancelled) it warns and continues WITHOUT the push rather than
    aborting the run. If -WorkbookShareUrl is omitted it CREATES a workbook in
    your OneDrive and prints the link (and opens it with -OpenWorkbook).
    -TenantId / -ClientId have zero-setup defaults (below). Sign-in is via MSAL
    (silent / IWA / interactive) when MSAL.PS is installed, otherwise device code.

.PARAMETER TenantId / ClientId
    Entra tenant and public-client app id for the Graph sign-in. Both default
    to a no-registration config: ClientId is the Microsoft Graph PowerShell
    public client (pre-consented for delegated Files.ReadWrite.All in most
    tenants) and TenantId is 'common', so the tenant is determined by whichever
    account signs in. Override either to use your own app or pin a tenant.
    Tokens live in process memory only and are never written to disk.

.PARAMETER WorkbookShareUrl
    Optional sharing link to an existing target .xlsx (OneDrive or SharePoint).
    The worksheet named by -WorksheetName is updated in place. If omitted,
    -PushToM365 creates a new workbook in your OneDrive instead.

.PARAMETER WorksheetName
    Worksheet to write within the workbook (default 'Status').

.PARAMETER OpenWorkbook
    Open the M365 workbook in your default browser once it's created/resolved.

.EXAMPLE
    # Dry run - evaluate the gates, reboot nothing.
    .\Invoke-RollingReboot.ps1 -vCenter vcsa.lab.local `
        -VMHosts esx01.lab.local,esx02.lab.local,esx07.lab.local -WhatIfMode

.EXAMPLE
    # Resume a halted run.
    .\Invoke-RollingReboot.ps1 -vCenter vcsa.lab.local `
        -VMHosts esx01.lab.local,esx02.lab.local -Resume

.EXAMPLE
    # Multiple vCenters - each host is auto-matched to the vCenter that owns it.
    .\Invoke-RollingReboot.ps1 -vCenter vc1.lab.local,vc2.lab.local `
        -VMHosts esx01.lab.local,esx14.lab.local,esx27.lab.local -AllClustersAtOnce

.EXAMPLE
    # Hosts (and optionally their vCenter) come from a file. CSV:
    #   VMHost,vCenter
    #   esx01.lab.local,vc1.lab.local
    #   esx14.lab.local,vc2.lab.local
    .\Invoke-RollingReboot.ps1 -InputFile .\hosts.csv

    # or JSON:
    #   [ { "VMHost": "esx01.lab.local", "vCenter": "vc1.lab.local" },
    #     { "VMHost": "esx14.lab.local", "vCenter": "vc2.lab.local" } ]
    .\Invoke-RollingReboot.ps1 -InputFile .\hosts.json -AllClustersAtOnce

.EXAMPLE
    # Zero-setup M365 push: no app registration, no tenant id - just the
    # workbook link. You sign in once and the tenant is resolved from your
    # account.
    .\Invoke-RollingReboot.ps1 -vCenter vcsa.lab.local `
        -VMHosts esx01.lab.local,esx02.lab.local `
        -PushToM365 -WorkbookShareUrl 'https://contoso-my.sharepoint.com/:x:/g/personal/...'

.EXAMPLE
    # M365 push with your own Entra app registration and a pinned tenant.
    .\Invoke-RollingReboot.ps1 -vCenter vcsa.lab.local `
        -VMHosts esx01.lab.local,esx02.lab.local `
        -PushToM365 -TenantId $tid -ClientId $cid `
        -WorkbookShareUrl 'https://contoso-my.sharepoint.com/:x:/g/personal/...'

.EXAMPLE
    # Only reboot hosts whose iDRAC has a staged change waiting for a reboot.
    # You are prompted for the iDRAC username/password (never passed on the
    # command line, so they don't land in shell history).
    .\Invoke-RollingReboot.ps1 -vCenter vcsa.lab.local `
        -VMHosts esx01.lab.local,esx02.lab.local -RebootOnlyIfStaged

.EXAMPLE
    # Dry run from a CSV, all clusters at once, WITH the Dell/iDRAC staged check
    # (read-only: queries each iDRAC, reports what is staged, reboots nothing).
    .\Invoke-RollingReboot.ps1 -InputFile .\hosts.csv `
        -AllClustersAtOnce -WhatIfMode -CheckIdracStaged

.EXAMPLE
    # Same, plus M365: detect access, auto-create a workbook in OneDrive, push
    # the live status to it, and open the link. (M365 is best-effort - if it's
    # not available the run still proceeds without it.)
    .\Invoke-RollingReboot.ps1 -InputFile .\hosts.csv `
        -AllClustersAtOnce -WhatIfMode -CheckIdracStaged -PushToM365 -OpenWorkbook

.EXAMPLE
    # Long dry run with the live status page popped open in your browser. The
    # local report auto-refreshes from the file (no web server / Python), so you
    # can watch every cluster progress while the run works through the hosts.
    .\Invoke-RollingReboot.ps1 -InputFile .\hosts.csv `
        -AllClustersAtOnce -WhatIfMode -CheckIdracStaged -OpenStatus

.NOTES
    Self-contained: a single .ps1. The only runtime dependency is the
    VMware.PowerCLI module (the iDRAC Redfish client is embedded). MSAL.PS is
    optional and only affects M365 sign-in (it enables silent / Integrated
    Windows Auth); without it the M365 push falls back to device-code sign-in.
    State, logs, and the HTML report are written under -WorkDir.
#>

[CmdletBinding()]
param(
    # vCenter(s) and hosts may also come from -InputFile, so neither is
    # Mandatory; the script validates that a new run has at least one of each.
    [string[]] $vCenter,
    [string[]] $VMHosts,
    [string]   $InputFile,
    [pscredential] $Credential,
    [int]    $Port = 443,
    [switch] $Resume,
    [string] $RunId,
    [ValidateRange(1,720)]
    [int]    $RebootTimeoutMin  = 30,
    [ValidateRange(1,1440)]
    [int]    $ResyncTimeoutMin  = 60,
    [ValidateSet('EnsureAccessibility','Full','NoDataMigration')]
    [string] $VsanMigrationMode = 'EnsureAccessibility',   # matches PowerCLI VsanDataMigrationMode enum
    [switch] $StrictPrecheck,   # require green pre-check; default tolerates yellow if no inaccessible objects
    [switch] $FailOnYellow,
    [switch] $WhatIfMode,
    [switch] $OpenStatus,   # open the live status.html in the default browser (no web server needed)
    [ValidateRange(1,64)]
    [int]    $MaxParallelClusters = 8,
    [switch] $AllClustersAtOnce,   # ignore -MaxParallelClusters; run every cluster concurrently
    # ---- iDRAC (Dell) staged-config gate (optional) ----
    # Aliases: the same switch reads naturally as a "check" in WhatIf/preview runs.
    [Alias('CheckIdracStaged','DellStagedCheck','IdracCheck')]
    [switch] $RebootOnlyIfStaged,  # only reboot a host whose iDRAC has a staged change waiting for reboot
    [pscredential] $IdracCredential,
    [int]    $IdracPort = 443,
    [string] $WorkDir = (Join-Path (Get-Location) 'RollingReboot'),
    # ---- M365 push (optional) ----
    [switch] $PushToM365,
    # Defaults are zero-setup: the Microsoft Graph PowerShell public client
    # (pre-consented for delegated Files.ReadWrite.All in most tenants) and the
    # 'common' authority, so the tenant is whatever account you sign in with.
    # Override either to use your own app registration or pin a tenant.
    [string] $TenantId = 'common',
    [string] $ClientId = '14d82eec-204b-4c2f-b7e8-296a70dab67e',
    [string] $WorkbookShareUrl,
    [string] $WorksheetName = 'Status',
    [switch] $OpenWorkbook   # open the workbook in the default browser once created/resolved
)

$ErrorActionPreference = 'Stop'
$StateDir  = Join-Path $WorkDir 'state'
$LogDir    = Join-Path $WorkDir 'logs'
$ReportDir = Join-Path $WorkDir 'report'
foreach ($d in $StateDir, $LogDir, $ReportDir) { New-Item -ItemType Directory -Path $d -Force | Out-Null }

# =====================================================================
# region State manager (cross-process safe via named mutex)
# =====================================================================
$MutexName = 'Global\RollingRebootState'

function Get-StatePath ([string]$Id) { Join-Path $StateDir "state_$Id.json" }

# Run $Action while holding the cross-process state mutex. IMPORTANT: pass a
# plain scriptblock, never one piped through .GetNewClosure(). A closure is
# rebound to a fresh module scope whose function lookup falls back to GLOBAL,
# so the script's own helpers (Read-State / Write-StateAtomic) become invisible
# when the script is run the normal way (& .\Invoke-RollingReboot.ps1) - it
# only "works" under pwsh -File. A plain scriptblock keeps script-scope
# function resolution and still sees caller variables via the scope chain.
function Invoke-WithStateLock ([scriptblock]$Action) {
    $m = New-Object System.Threading.Mutex($false, $MutexName)
    [void]$m.WaitOne()
    try { & $Action } finally { $m.ReleaseMutex(); $m.Dispose() }
}

function Read-State ([string]$Path) {
    Get-Content -Raw -Path $Path | ConvertFrom-Json
}

function Write-StateAtomic ([object]$State, [string]$Path) {
    $tmp = "$Path.tmp"
    $State | ConvertTo-Json -Depth 10 | Set-Content -Path $tmp -Encoding UTF8
    Move-Item -Path $tmp -Destination $Path -Force
}

# NOTE: launcher-side per-host/per-cluster state updates used to live here as
# Update-HostState / Update-ClusterState, but they were never called - the
# per-cluster workers run in separate processes and mutate state with their own
# self-contained Set-HostState / Set-ClusterState. The dead copies (which also
# carried the .GetNewClosure() bug noted above) have been removed.
# endregion

# =====================================================================
# region Optional host/vCenter input file (CSV or JSON)
# =====================================================================
# CSV : a 'VMHost' column (required; 'Host'/'Name' also accepted) and an
#       optional 'vCenter' column per row.
# JSON: most natural is to list a vCenter once per group of hosts -
#         [ { "vCenter": "vc1.lab.local", "VMHosts": ["esx01","esx02"] },
#           { "vCenter": "vc2.lab.local", "VMHosts": ["esx10"] } ]
#       Also accepted: an object map { "vc1.lab.local": ["esx01","esx02"] },
#       a flat array of hostname strings, and per-host objects
#       { "VMHost": "...", "vCenter": "..." }. A host's own vCenter overrides
#       its group's; a host with no vCenter is auto-resolved across all
#       connected vCenters.
function Read-HostInputFile ([string]$Path) {
    if (-not (Test-Path $Path)) { throw "Input file not found: $Path" }
    $out  = New-Object System.Collections.Generic.List[object]
    $pick = {
        param($obj)
        foreach ($n in 'VMHost','Host','Name') {
            if ($obj.PSObject.Properties[$n] -and $obj.$n) { return [string]$obj.$n }
        }
        return $null
    }
    switch ([IO.Path]::GetExtension($Path).ToLowerInvariant()) {
        '.csv' {
            foreach ($r in (Import-Csv -Path $Path)) {
                $hn = & $pick $r
                if (-not $hn) { throw "CSV row is missing a VMHost/Host/Name column: $($r | ConvertTo-Json -Compress)" }
                $vc = if ($r.PSObject.Properties['vCenter']) { [string]$r.vCenter } else { $null }
                $out.Add([pscustomobject]@{ VMHost = $hn.Trim(); vCenter = $(if ($vc) { $vc.Trim() } else { $null }) })
            }
        }
        '.json' {
            $json = Get-Content -Raw -Path $Path | ConvertFrom-Json
            # Add one host. $item is a hostname string or a {VMHost[,vCenter]}
            # object; $groupVc is the group's vCenter (used when the host itself
            # doesn't name one).
            $addHost = {
                param($item, $groupVc)
                if ($item -is [string]) {
                    $out.Add([pscustomobject]@{ VMHost = $item.Trim(); vCenter = $(if ($groupVc) { ([string]$groupVc).Trim() } else { $null }) })
                    return
                }
                $hn = & $pick $item
                if (-not $hn) { throw "JSON host entry is missing a VMHost/Host/Name: $($item | ConvertTo-Json -Compress)" }
                $vc = if ($item.PSObject.Properties['vCenter'] -and $item.vCenter) { [string]$item.vCenter } else { $groupVc }
                $out.Add([pscustomobject]@{ VMHost = $hn.Trim(); vCenter = $(if ($vc) { ([string]$vc).Trim() } else { $null }) })
            }
            if ($json -is [System.Management.Automation.PSCustomObject] -and -not $json.PSObject.Properties['VMHosts']) {
                # Object map: { "vc1": ["h1","h2"], "vc2": ["h3"] }
                foreach ($prop in $json.PSObject.Properties) {
                    foreach ($h in @($prop.Value)) { & $addHost $h $prop.Name }
                }
            } else {
                # Array of: hostname strings, single {VMHost[,vCenter]} objects,
                # and/or groups { "vCenter": "...", "VMHosts": [ ... ] } so a
                # vCenter is listed once for many hosts. (A lone group object is
                # also accepted.)
                foreach ($it in @($json)) {
                    if ($it -isnot [string] -and $it.PSObject.Properties['VMHosts']) {
                        $gvc = if ($it.PSObject.Properties['vCenter']) { $it.vCenter } else { $null }
                        foreach ($h in @($it.VMHosts)) { & $addHost $h $gvc }
                    } else {
                        & $addHost $it $null
                    }
                }
            }
        }
        default { throw "Input file must be .csv or .json: $Path" }
    }
    return $out
}
# endregion

# =====================================================================
# region Run setup: new run or resume
# =====================================================================
if ($Resume) {
    if (-not $RunId) {
        $latest = Get-ChildItem $StateDir -Filter 'state_*.json' |
                  Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if (-not $latest) { throw 'No prior run found to resume.' }
        $RunId = $latest.BaseName -replace '^state_'
    }
    $StatePath = Get-StatePath $RunId
    if (-not (Test-Path $StatePath)) { throw "No state file for run '$RunId'." }
    Write-Host "Resuming run $RunId" -ForegroundColor Yellow
} else {
    if (-not $RunId) { $RunId = Get-Date -Format 'yyyyMMdd_HHmmss' }
    $StatePath = Get-StatePath $RunId
}

if (-not (Get-Module -ListAvailable VMware.PowerCLI)) {
    throw 'VMware.PowerCLI module not found. Install-Module VMware.PowerCLI'
}

# Quiet PowerCLI's import noise so it doesn't bury the run's output: the
# "deprecated" notice (warning stream, 3) and the "Welcome to VMware PowerCLI"
# banner (information stream, 6). Real errors (stream 2) still surface. (The
# CEIP nag is written straight to the console, bypassing all PS streams, so it
# can't be redirected - silence it once with
# 'Set-PowerCLIConfiguration -ParticipateInCEIP $false -Scope User'.)
Import-Module VMware.PowerCLI 3>$null 6>$null | Out-Null
# DefaultVIServerMode Multiple lets the launcher hold connections to several
# vCenters at once (needed for multi-vCenter host resolution); without it
# PowerCLI prompts on the second Connect-VIServer and fails non-interactively.
Set-PowerCLIConfiguration -InvalidCertificateAction Ignore -DefaultVIServerMode Multiple -Confirm:$false -Scope Session | Out-Null

# Auth: ONE credential (or SSPI) is used for ALL vCenters. Per vCenter the
# order is: 1) -Credential if supplied, 2) SSPI passthrough of the logged-in
# Windows user, 3) interactive prompt (then reused for the remaining vCenters).
# The resolved credential is carried in $cred so the per-cluster workers connect
# the same way ($cred stays $null only for SSPI). NOTE: a single -Credential and
# -Port apply to every vCenter; per-vCenter creds/ports are not supported.
$cred = $Credential

# Merge host inputs from -VMHosts and -InputFile into a single list of entries,
# each with an optional per-host vCenter. The vCenters to use are the union of
# -vCenter and any vCenter named per host. Runs for both new and resume so
# $VMHosts is populated for the resume host-validation below.
$hostEntries = New-Object System.Collections.Generic.List[object]
foreach ($h in $VMHosts) { $hostEntries.Add([pscustomobject]@{ VMHost = $h; vCenter = $null }) }
if ($InputFile) { foreach ($e in (Read-HostInputFile $InputFile)) { $hostEntries.Add($e) } }

$seen = @{}; $hostList = New-Object System.Collections.Generic.List[object]
foreach ($e in $hostEntries) {
    $k = $e.VMHost.ToLowerInvariant()
    if (-not $seen.ContainsKey($k)) { $seen[$k] = $e; $hostList.Add($e) }
    elseif ($e.vCenter -and -not $seen[$k].vCenter) { $seen[$k].vCenter = $e.vCenter }   # fill in a vCenter if a later source named one
}
$VMHosts = @($hostList.VMHost)
$pinnedVcs = @($hostList | ForEach-Object { $_.vCenter } | Where-Object { $_ })
$allVCenters = @(@($vCenter) + $pinnedVcs | Where-Object { $_ } | Select-Object -Unique)

if (-not $Resume) {
    # New run: resolve the flat host list against every vCenter and group hosts
    # by (vCenter, cluster). One job per group later; within a group, one host
    # at a time. Hosts in a cluster that aren't listed are left untouched.

    # Record how this run was invoked, and the command to continue it.
    $scriptName = Split-Path -Leaf $PSCommandPath
    $argText = foreach ($kv in $PSBoundParameters.GetEnumerator()) {
        $k = $kv.Key; $v = $kv.Value
        if     ($v -is [pscredential])                                 { "-$k (supplied; not stored)" }   # never record credentials
        elseif ($v -is [System.Management.Automation.SwitchParameter]) { if ($v.IsPresent) { "-$k" } }
        elseif ($v -is [array])                                        { "-$k $($v -join ',')" }
        else                                                           { "-$k `"$v`"" }
    }
    $invocationCmd = ".\$scriptName " + (($argText | Where-Object { $_ }) -join ' ')
    $resumeCmd = ".\$scriptName -vCenter $($allVCenters -join ',') -VMHosts $($VMHosts -join ',')" +
                 $(if ($Port -ne 443) { " -Port $Port" }) + " -Resume -RunId $RunId"

    $state = [ordered]@{
        RunId         = $RunId
        vCenters      = @($allVCenters)
        StartTime     = (Get-Date).ToString('o')
        Invocation    = $invocationCmd
        ResumeCommand = $resumeCmd
        Clusters      = [ordered]@{}
    }

    if ($hostList.Count -eq 0) { throw 'No hosts to reboot. Provide -VMHosts and/or -InputFile.' }
    if (-not $allVCenters)     { throw 'No vCenter given. Provide -vCenter and/or a vCenter for each host in -InputFile.' }

    # Connect to every vCenter (the union of -vCenter and per-host vCenters);
    # host resolution needs a live connection to each.
    $conns = [ordered]@{}
    foreach ($vc in $allVCenters) {
        try {
            if ($cred) { $conns[$vc] = Connect-VIServer -Server $vc -Port $Port -Credential $cred -ErrorAction Stop }
            else       { $conns[$vc] = Connect-VIServer -Server $vc -Port $Port -ErrorAction Stop }   # SSPI
            Write-Host "Connected to $vc as $($conns[$vc].User)" -ForegroundColor Cyan
        } catch {
            if ($cred) { throw }   # an explicit credential failed - don't silently re-prompt
            Write-Host "SSPI to $vc failed; prompting for credentials (reused for all vCenters)." -ForegroundColor Yellow
            $cred = Get-Credential -Message 'vCenter credentials'
            $conns[$vc] = Connect-VIServer -Server $vc -Port $Port -Credential $cred -ErrorAction Stop
        }
    }

    # Resolve each host to its vCenter + cluster. If the input pinned a vCenter
    # for the host, look only there; otherwise search every connected vCenter
    # and a name found on more than one is ambiguous (stops the run before
    # anything is touched).
    $byCluster = [ordered]@{}   # key "vc / cluster" -> @{ VCenter; Cluster; Hosts }
    foreach ($entry in $hostList) {
        $name = $entry.VMHost
        $searchVcs = if ($entry.vCenter) { @($entry.vCenter) } else { @($conns.Keys) }
        $foundVc = $null; $foundHost = $null; $foundCl = $null
        foreach ($vc in $searchVcs) {
            if (-not $conns.Contains($vc)) { throw "Host '$name' is pinned to vCenter '$vc', which is not connected." }
            $vmh = Get-VMHost -Name $name -Server $conns[$vc] -ErrorAction SilentlyContinue
            if ($vmh) {
                if ($foundVc) { throw "Host '$name' exists on multiple vCenters ($foundVc and $vc); ambiguous - pin it to one (a vCenter column/field in -InputFile) or run them separately." }
                $foundVc = $vc; $foundHost = $vmh
                $foundCl = $vmh | Get-Cluster -Server $conns[$vc] -ErrorAction SilentlyContinue
            }
        }
        if (-not $foundHost) {
            $where = if ($entry.vCenter) { "vCenter '$($entry.vCenter)'" } else { "any vCenter: $($allVCenters -join ', ')" }
            throw "Host '$name' not found on $where."
        }
        if (-not $foundCl) { throw "Host '$name' ($foundVc) is not in a cluster (standalone hosts are not supported)." }
        $key = "$foundVc / $($foundCl.Name)"
        if (-not $byCluster.Contains($key)) {
            $byCluster[$key] = @{ VCenter = $foundVc; Cluster = $foundCl; Hosts = [System.Collections.Generic.List[object]]::new() }
        }
        $byCluster[$key].Hosts.Add($foundHost)
    }

    foreach ($key in $byCluster.Keys) {
        $entry = $byCluster[$key]
        $cl = $entry.Cluster
        if ($cl.DrsAutomationLevel -ne 'FullyAutomated') {
            Write-Warning "$key : DRS is '$($cl.DrsAutomationLevel)'; evacuation may stall."
        }
        $hostMap = [ordered]@{}
        foreach ($h in ($entry.Hosts | Sort-Object Name)) {
            $hostMap[$h.Name] = [ordered]@{
                Status         = 'Pending'
                Message        = ''
                BootTimeBefore = $h.ExtensionData.Runtime.BootTime.ToUniversalTime().ToString('o')
                # Current boot time; the worker refreshes this after a reboot so
                # the report can show post-reboot uptime. Starts == BootTimeBefore.
                BootTime       = $h.ExtensionData.Runtime.BootTime.ToUniversalTime().ToString('o')
                # Was the host ALREADY in maintenance mode when the run began?
                # Journaled here (not re-read live) so a resume after a crash
                # mid-evacuation can tell a host WE parked in MM apart from one
                # that was pre-existing in MM. See the worker's $wasInMM logic.
                InMaintenanceAtStart = ($h.ConnectionState -eq 'Maintenance')
                # iDRAC gate fields (populated only under -RebootOnlyIfStaged).
                IdracIp           = $null
                CurrentSysProfile = $null
                StagedSysProfile  = $null
                PendingReboot     = $null
                UpdatedAt      = (Get-Date).ToString('o')
                CompletedAt    = $null
            }
        }
        $state.Clusters[$key] = [ordered]@{
            VCenter     = $entry.VCenter
            ClusterName = $cl.Name
            Status      = 'Pending'
            VsanEnabled = [bool]$cl.VsanEnabled
            Hosts       = $hostMap
        }
    }
    Invoke-WithStateLock { Write-StateAtomic $state $StatePath }
    Write-Host "New run $RunId : $(($VMHosts | Select-Object -Unique).Count) host(s) across $($state.Clusters.Count) cluster(s) on $($conns.Count) vCenter(s)" -ForegroundColor Cyan

    foreach ($vc in $conns.Keys) { Disconnect-VIServer -Server $conns[$vc] -Confirm:$false }
} else {
    # Resume: the launcher needs no vCenter connection (workers connect
    # themselves). Just validate the requested hosts exist in the saved run.
    $s = Read-State $StatePath
    $known = foreach ($cKey in $s.Clusters.PSObject.Properties.Name) {
        $s.Clusters.$cKey.Hosts.PSObject.Properties.Name
    }
    $missing = $VMHosts | Where-Object { $known -notcontains $_ }
    if ($missing) { throw "Host(s) not in resumed run: $($missing -join ', '). Start a new run instead." }
}
# endregion

# =====================================================================
# region HTML reporter
# =====================================================================
function New-StatusHtml ([string]$StatePath, [string]$OutFile) {
    $s = Read-State $StatePath
    $rows = New-Object System.Collections.Generic.List[string]
    $colors = @{
        Pending='#666'; EnteringMM='#b8860b'; Rebooting='#b8860b'
        Validating='#1e6fb8'; Done='#1e8449'; Failed='#b03a2e'; Skipped='#666'
    }
    $totalDone = 0; $totalHosts = 0; $totalSkipped = 0
    foreach ($cName in $s.Clusters.PSObject.Properties.Name) {
        $c = $s.Clusters.$cName
        $hNames = $c.Hosts.PSObject.Properties.Name
        $done = @($hNames | Where-Object { $c.Hosts.$_.Status -eq 'Done' }).Count
        $totalDone += $done; $totalHosts += $hNames.Count
        $totalSkipped += @($hNames | Where-Object { $c.Hosts.$_.Status -eq 'Skipped' }).Count
        $pct = if ($hNames.Count) { [int](100 * $done / $hNames.Count) } else { 0 }
        $cColor = if ($c.Status -eq 'Halted') {'#b03a2e'} elseif ($done -eq $hNames.Count) {'#1e8449'} else {'#1e6fb8'}
        $rows.Add("<tr class='cluster'><td colspan='4'><b>$([System.Web.HttpUtility]::HtmlEncode($cName))</b> &nbsp; <span style='color:$cColor'>$($c.Status)</span>" +
                  " &nbsp; $done / $($hNames.Count) hosts" +
                  " <div class='bar'><div class='fill' style='width:${pct}%;background:$cColor'></div></div></td></tr>")
        foreach ($hName in $hNames) {
            $h = $c.Hosts.$hName
            $col = $colors[$h.Status]; if (-not $col) { $col = '#666' }
            $upd = ([datetime]$h.UpdatedAt).ToString('HH:mm:ss')
            $msg = [System.Web.HttpUtility]::HtmlEncode([string]$h.Message)
            $rows.Add("<tr><td>$([System.Web.HttpUtility]::HtmlEncode($hName))</td><td style='color:$col;font-weight:600'>$($h.Status)</td><td>$upd</td><td>$msg</td></tr>")
        }
    }
    $encRun = [System.Web.HttpUtility]::HtmlEncode([string]$s.RunId)
    $encVc  = [System.Web.HttpUtility]::HtmlEncode(($s.vCenters -join ', '))
    $stamp  = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    @"
<!DOCTYPE html><html><head><meta charset='utf-8'>
<meta http-equiv='refresh' content='15'>
<title>Rolling Reboot $encRun</title>
<style>
 body{font-family:Segoe UI,Arial,sans-serif;background:#14161a;color:#ddd;margin:24px}
 h1{font-size:20px} .sub{color:#888;font-size:13px;margin-bottom:16px}
 table{border-collapse:collapse;width:100%;max-width:1100px}
 td{padding:6px 12px;border-bottom:1px solid #2a2d33;font-size:14px}
 tr.cluster td{background:#1d2026;padding-top:14px}
 .bar{height:6px;background:#2a2d33;border-radius:3px;margin-top:6px;max-width:420px}
 .fill{height:6px;border-radius:3px}
</style></head><body>
<h1>Rolling Reboot &mdash; Run $encRun</h1>
<div class='sub'>vCenter(s): $encVc &nbsp;|&nbsp; Overall: $totalDone / $totalHosts done$(if ($totalSkipped) { " ($totalSkipped skipped)" }) &nbsp;|&nbsp; Generated $stamp (auto-refresh 15s)</div>
<table><tr style='color:#999'><td>Host</td><td>Status</td><td>Updated</td><td>Detail</td></tr>
$($rows -join "`n")
</table></body></html>
"@ | Set-Content -Path $OutFile -Encoding UTF8
}
Add-Type -AssemblyName System.Web
# endregion

# =====================================================================
# region M365 Excel push via Graph (optional)
# =====================================================================
# Tokens live in launcher process memory ONLY. Nothing is written to disk.
# Auth order: 1) MSAL silent / Integrated Windows Auth (logged-in user, no
# prompt), 2) MSAL interactive (browser; usually silent SSO on an
# Entra-joined box via PRT), 3) raw device code as last resort.
$script:GraphTok = $null   # @{ AccessToken; RefreshToken; ExpiresAt }
$script:GraphItem = $null
$script:GraphWebUrl = $null   # webUrl of the workbook (set when auto-provisioned)
$script:UseMsal = [bool](Get-Module -ListAvailable MSAL.PS)
$script:XlInit = $false    # has the workbook been laid out once this run?
$script:XlSig  = $null     # per-row signatures of the last push, for change detection

function Get-GraphToken {
    $scopes = @('https://graph.microsoft.com/Files.ReadWrite.All')

    if ($script:UseMsal) {
        Import-Module MSAL.PS -ErrorAction SilentlyContinue
        # Silent first (in-memory MSAL cache from earlier in this run)
        try {
            $t = Get-MsalToken -ClientId $ClientId -TenantId $TenantId -Scopes $scopes -Silent -ErrorAction Stop
            return $t.AccessToken
        } catch { }
        # Integrated Windows Auth: logged-in user, zero prompts.
        # Note: blocked if Conditional Access requires MFA for this app.
        try {
            $t = Get-MsalToken -ClientId $ClientId -TenantId $TenantId -Scopes $scopes -IntegratedWindowsAuth -ErrorAction Stop
            Write-Host 'M365: signed in silently as logged-in Windows user' -ForegroundColor Cyan
            return $t.AccessToken
        } catch {
            Write-Host "M365: IWA unavailable ($($_.Exception.Message.Split("`n")[0])), trying interactive" -ForegroundColor Yellow
        }
        # Interactive browser: on a joined box with a PRT this is one
        # click or fully silent, and satisfies MFA if required.
        try {
            $t = Get-MsalToken -ClientId $ClientId -TenantId $TenantId -Scopes $scopes -Interactive -ErrorAction Stop
            return $t.AccessToken
        } catch {
            Write-Warning "M365 interactive auth failed; falling back to device code."
        }
    } else {
        Write-Host 'MSAL.PS module not found (Install-Module MSAL.PS for silent SSO); using device code.' -ForegroundColor Yellow
    }

    # ---- Device code fallback (raw REST, memory-only tokens) ----
    $scope = 'https://graph.microsoft.com/Files.ReadWrite.All offline_access'
    if ($script:GraphTok) {
        if ($script:GraphTok.ExpiresAt -gt (Get-Date).AddMinutes(2)) { return $script:GraphTok.AccessToken }
        try {
            $r = Invoke-RestMethod -Method Post `
                -Uri "https://login.microsoftonline.com/$TenantId/oauth2/v2.0/token" `
                -Body @{ client_id=$ClientId; grant_type='refresh_token'
                         refresh_token=$script:GraphTok.RefreshToken; scope=$scope }
            Set-GraphToken $r; return $r.access_token
        } catch { Write-Warning 'Token refresh failed; new device code sign-in.' }
    }
    $dc = Invoke-RestMethod -Method Post `
        -Uri "https://login.microsoftonline.com/$TenantId/oauth2/v2.0/devicecode" `
        -Body @{ client_id=$ClientId; scope=$scope }
    Write-Host "`nM365 sign-in: $($dc.message)`n" -ForegroundColor Yellow
    while ($true) {
        Start-Sleep -Seconds $dc.interval
        try {
            $r = Invoke-RestMethod -Method Post `
                -Uri "https://login.microsoftonline.com/$TenantId/oauth2/v2.0/token" `
                -Body @{ client_id=$ClientId; device_code=$dc.device_code
                         grant_type='urn:ietf:params:oauth:grant-type:device_code' }
            Set-GraphToken $r; return $r.access_token
        } catch {
            $e = ($_.ErrorDetails.Message | ConvertFrom-Json).error
            if ($e -ne 'authorization_pending') { throw "Device code auth failed: $e" }
        }
    }
}

function Set-GraphToken ($r) {
    $script:GraphTok = @{
        AccessToken  = $r.access_token
        RefreshToken = $r.refresh_token
        ExpiresAt    = (Get-Date).AddSeconds($r.expires_in)
    }
}

# Best-effort: decode the access token (a JWT) to report which account/tenant
# the sign-in actually resolved to. Purely informational - wrapped so a decode
# failure never breaks the run.
function Show-GraphIdentity ([string]$Token) {
    try {
        $p = $Token.Split('.')[1].Replace('-','+').Replace('_','/')
        switch ($p.Length % 4) { 2 { $p += '==' } 3 { $p += '=' } }
        $claims = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($p)) | ConvertFrom-Json
        $who = $claims.upn; if (-not $who) { $who = $claims.preferred_username }
        Write-Host "M365: signed in as $who (tenant $($claims.tid))" -ForegroundColor Cyan
    } catch { }
}

# Create a new .xlsx in the signed-in user's OneDrive with one worksheet named
# $WorksheetName, and return its drive/item ids + webUrl. Builds a minimal valid
# OOXML package inline (no Excel/COM needed) so -PushToM365 can stand up its own
# report when no -WorkbookShareUrl was supplied.
function New-GraphWorkbook ([string]$Token, [string]$Name) {
    Add-Type -AssemblyName System.IO.Compression | Out-Null
    $parts = [ordered]@{
        '[Content_Types].xml' = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/><Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/></Types>'
        '_rels/.rels'         = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>'
        'xl/workbook.xml'     = ('<?xml version="1.0" encoding="UTF-8" standalone="yes"?><workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="{0}" sheetId="1" r:id="rId1"/></sheets></workbook>' -f [System.Security.SecurityElement]::Escape($WorksheetName))
        'xl/_rels/workbook.xml.rels' = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/></Relationships>'
        'xl/worksheets/sheet1.xml' = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData/></worksheet>'
    }
    $ms = New-Object System.IO.MemoryStream
    $zip = New-Object System.IO.Compression.ZipArchive($ms, [System.IO.Compression.ZipArchiveMode]::Create, $true)
    foreach ($k in $parts.Keys) {
        $entry = $zip.CreateEntry($k)
        $sw = New-Object System.IO.StreamWriter($entry.Open())
        $sw.Write($parts[$k]); $sw.Flush(); $sw.Dispose()
    }
    $zip.Dispose(); $bytes = $ms.ToArray(); $ms.Dispose()
    $item = Invoke-RestMethod -Headers @{ Authorization = "Bearer $Token" } -Method Put `
        -Uri "https://graph.microsoft.com/v1.0/me/drive/root:/$($Name):/content" `
        -Body $bytes -ContentType 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'
    @{ Drive = $item.parentReference.driveId; Item = $item.id; WebUrl = $item.webUrl }
}

function Resolve-GraphWorkbook ([string]$Token) {
    if ($script:GraphItem) { return $script:GraphItem }
    $b = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($WorkbookShareUrl))
    $shareId = 'u!' + $b.TrimEnd('=').Replace('/','_').Replace('+','-')
    $item = Invoke-RestMethod -Headers @{Authorization="Bearer $Token"} `
        -Uri "https://graph.microsoft.com/v1.0/shares/$shareId/driveItem?`$select=id,parentReference"
    $script:GraphItem = @{ Drive = $item.parentReference.driveId; Item = $item.id }
    return $script:GraphItem
}

function Push-StatusToExcel ([string]$StatePath) {
    try {
        $token = Get-GraphToken
        $wb = Resolve-GraphWorkbook $token
        $base = "https://graph.microsoft.com/v1.0/drives/$($wb.Drive)/items/$($wb.Item)/workbook/worksheets('$WorksheetName')"
        $hdr = @{ Authorization = "Bearer $token"; 'Content-Type' = 'application/json' }

        $s = Read-State $StatePath
        $nowUtc = (Get-Date).ToUniversalTime()

        # Overall progress across all clusters.
        $done = 0; $total = 0
        foreach ($cN in $s.Clusters.PSObject.Properties.Name) {
            foreach ($hN in $s.Clusters.$cN.Hosts.PSObject.Properties.Name) {
                $total++
                if ($s.Clusters.$cN.Hosts.$hN.Status -eq 'Done') { $done++ }
            }
        }

        # One rectangular block: a run-metadata header (invocation, resume
        # command, etc.), a spacer, the host table header, then one row per
        # host with its vCenter, boot time, and uptime. Rows padded to 8 cols.
        $cols = 8
        $row  = { param($cells) $r = @($cells); while ($r.Count -lt $cols) { $r += '' }; ,$r }
        $values = New-Object System.Collections.Generic.List[object]
        $values.Add((& $row @('Rolling Reboot Status')))
        $values.Add((& $row @('Run ID',      [string]$s.RunId)))
        $values.Add((& $row @('vCenters',    ($s.vCenters -join ', '))))
        $values.Add((& $row @('Started',     (Get-Date $s.StartTime).ToString('yyyy-MM-dd HH:mm:ss'))))
        $values.Add((& $row @('Generated',   (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))))
        $values.Add((& $row @('Progress',    "$done / $total hosts done")))
        $values.Add((& $row @('Invocation',  [string]$s.Invocation)))
        $values.Add((& $row @('Resume with', [string]$s.ResumeCommand)))
        $values.Add((& $row @('')))   # spacer
        $values.Add((& $row @('vCenter','Cluster','Host','Status','Updated','Boot time (UTC)','Uptime','Detail')))
        foreach ($cName in $s.Clusters.PSObject.Properties.Name) {
            $vcDisp = [string]$s.Clusters.$cName.VCenter
            $clDisp = if ($s.Clusters.$cName.ClusterName) { [string]$s.Clusters.$cName.ClusterName } else { $cName }
            foreach ($hName in $s.Clusters.$cName.Hosts.PSObject.Properties.Name) {
                $h = $s.Clusters.$cName.Hosts.$hName
                $bootStr = ''; $uptime = ''
                if ($h.BootTime) {
                    $bt = ([datetimeoffset]$h.BootTime).UtcDateTime
                    $bootStr = $bt.ToString('yyyy-MM-dd HH:mm:ss')
                    $ts = $nowUtc - $bt
                    $uptime = '{0}d {1}h {2}m' -f $ts.Days, $ts.Hours, $ts.Minutes
                }
                $values.Add((& $row @($vcDisp, $clDisp, $hName, [string]$h.Status,
                              (Get-Date $h.UpdatedAt).ToString('yyyy-MM-dd HH:mm:ss'),
                              $bootStr, $uptime, [string]$h.Message)))
            }
        }
        $n = $values.Count
        $textRow = @('@','@','@','@','@','@','@','@')   # Text format (8 cols); see below

        # Per-row signature so we only rewrite rows that actually changed.
        $sigs = New-Object 'string[]' $n
        for ($i = 0; $i -lt $n; $i++) { $sigs[$i] = ($values[$i] -join [char]1) }

        if (-not $script:XlInit -or $null -eq $script:XlSig -or $script:XlSig.Count -ne $n) {
            # First push of the run (or the shape changed): lay out the whole
            # sheet. Clear first so a shorter run leaves no stale rows, then
            # write everything. Text format ('@') stops Excel coercing the
            # timestamps into date serials (confirmed against a live workbook).
            $numberFormat = New-Object 'object[]' $n
            for ($i = 0; $i -lt $n; $i++) { $numberFormat[$i] = $textRow }
            Invoke-RestMethod -Method Post -Headers $hdr `
                -Uri "$base/usedRange/clear" -Body '{"applyTo":"contents"}' | Out-Null
            Invoke-RestMethod -Method Patch -Headers $hdr `
                -Uri "$base/range(address='A1:H$n')" `
                -Body (@{ values = $values; numberFormat = $numberFormat } | ConvertTo-Json -Depth 5) | Out-Null
            $script:XlSig = $sigs
            $script:XlInit = $true
            return
        }

        # Subsequent pushes: patch only the rows whose content changed, grouped
        # into contiguous ranges to keep the call count down. (Row count is
        # fixed for the life of a run, so the full-rewrite branch above won't
        # re-trigger.)
        $changed = for ($i = 0; $i -lt $n; $i++) { if ($sigs[$i] -ne $script:XlSig[$i]) { $i } }
        if (-not $changed) { return }
        $groups = @(); $start = $null; $prev = $null
        foreach ($idx in $changed) {
            if     ($null -eq $start)   { $start = $idx; $prev = $idx }
            elseif ($idx -eq $prev + 1) { $prev = $idx }
            else   { $groups += ,@($start, $prev); $start = $idx; $prev = $idx }
        }
        if ($null -ne $start) { $groups += ,@($start, $prev) }
        foreach ($g in $groups) {
            $a = $g[0]; $b = $g[1]
            $rows = @(); $fmt = @()
            for ($i = $a; $i -le $b; $i++) { $rows += ,$values[$i]; $fmt += ,$textRow }
            $r1 = $a + 1; $r2 = $b + 1   # array index -> 1-based Excel row
            Invoke-RestMethod -Method Patch -Headers $hdr `
                -Uri "$base/range(address='A${r1}:H${r2}')" `
                -Body (@{ values = $rows; numberFormat = $fmt } | ConvertTo-Json -Depth 5) | Out-Null
        }
        $script:XlSig = $sigs
    } catch {
        Write-Warning "M365 push failed (non-fatal): $($_.Exception.Message)"
    }
}

if ($RebootOnlyIfStaged) {
    # Prompt for the iDRAC username/password so they never appear on the command
    # line or in shell history. -IdracCredential is only for unattended
    # automation (a PSCredential object, never a plaintext password).
    if (-not $IdracCredential) {
        $IdracCredential = Get-Credential -Message 'iDRAC credentials (used for all iDRACs)'
    }
    if (-not $IdracCredential) { throw 'iDRAC credentials are required for -RebootOnlyIfStaged.' }
    Write-Host 'iDRAC gate enabled: hosts reboot only if their iDRAC has a staged change pending.' -ForegroundColor Cyan
}

if ($PushToM365) {
    # Best-effort: detect M365 access up front. If sign-in fails (no M365, no
    # access, cancelled), warn and continue WITHOUT the Excel push rather than
    # aborting the reboot run. If no -WorkbookShareUrl was given, create a new
    # workbook in the signed-in user's OneDrive and report (and optionally open)
    # the link.
    try {
        Write-Host 'Detecting M365 access...' -ForegroundColor Cyan
        $tok = Get-GraphToken                 # sign-in up front, not mid-run
        Show-GraphIdentity $tok               # report resolved account/tenant
        if (-not $WorkbookShareUrl) {
            $wb = New-GraphWorkbook $tok ("RollingReboot_$RunId.xlsx")
            $script:GraphItem   = @{ Drive = $wb.Drive; Item = $wb.Item }
            $script:GraphWebUrl = $wb.WebUrl
            Write-Host "M365: created workbook -> $($wb.WebUrl)" -ForegroundColor Green
            if ($OpenWorkbook) { Start-Process $wb.WebUrl }
        } else {
            $null = Resolve-GraphWorkbook $tok
            $script:GraphWebUrl = $WorkbookShareUrl
        }
    } catch {
        Write-Warning "M365 not available ($($_.Exception.Message)); continuing without the Excel push."
        $PushToM365 = $false
    }
}
# endregion

# =====================================================================
# region Per-cluster worker
# =====================================================================
$clusterWorker = {
    param($vCenter, [pscredential]$Cred, $ClusterName, $ClusterKey, $StatePath, $MutexName,
          $RebootTimeoutMin, $ResyncTimeoutMin, $VsanMigrationMode,
          [bool]$FailOnYellow, [bool]$StrictPrecheck, [bool]$WhatIfMode, $LogDir, $RunStartTime, $Port,
          [bool]$RebootOnlyIfStaged, [pscredential]$IdracCredential, $IdracPort)

    # $ClusterName is the real cluster name (for PowerCLI Get-Cluster on the one
    # vCenter this worker connects to). $ClusterKey is "vCenter / cluster" - the
    # unique key into the state file and the label shown in logs, since cluster
    # names can repeat across vCenters.
    $safeKey = ($ClusterKey -replace '[^\w.-]+','_')
    $log = Join-Path $LogDir ("{0}_{1}.log" -f $safeKey, (Get-Date -Format 'yyyyMMdd_HHmmss'))
    function Write-Log ([string]$msg, [string]$lvl='INFO') {
        $line = "{0} [{1}] [{2}] {3}" -f (Get-Date -Format 'HH:mm:ss'), $lvl, $ClusterKey, $msg
        Add-Content -Path $log -Value $line; Write-Output $line
    }

    function Set-HostState ([string]$HostName, [string]$Status, [string]$Message='', [string]$BootTime=$null) {
        $m = New-Object System.Threading.Mutex($false, $MutexName)
        [void]$m.WaitOne()
        try {
            $s = Get-Content -Raw $StatePath | ConvertFrom-Json
            $h = $s.Clusters.$ClusterKey.Hosts.$HostName
            $h.Status = $Status; $h.Message = $Message
            $h.UpdatedAt = (Get-Date).ToString('o')
            if ($BootTime)            { $h.BootTime = $BootTime }
            if ($Status -eq 'Done')   { $h.CompletedAt = (Get-Date).ToString('o') }
            if ($Status -eq 'Failed') { $s.Clusters.$ClusterKey.Status = 'Halted' }
            $tmp = "$StatePath.tmp.$PID"
            $s | ConvertTo-Json -Depth 10 | Set-Content $tmp -Encoding UTF8
            Move-Item $tmp $StatePath -Force
        } finally { $m.ReleaseMutex(); $m.Dispose() }
    }
    function Set-ClusterState ([string]$Status) {
        $m = New-Object System.Threading.Mutex($false, $MutexName)
        [void]$m.WaitOne()
        try {
            $s = Get-Content -Raw $StatePath | ConvertFrom-Json
            $s.Clusters.$ClusterKey.Status = $Status
            $tmp = "$StatePath.tmp.$PID"
            $s | ConvertTo-Json -Depth 10 | Set-Content $tmp -Encoding UTF8
            Move-Item $tmp $StatePath -Force
        } finally { $m.ReleaseMutex(); $m.Dispose() }
    }

    function Fail ([string]$HostName, [string]$reason) {
        Write-Log $reason 'FAIL'
        Set-HostState $HostName 'Failed' $reason
        throw "[$ClusterKey] $reason"
    }

    # Record the iDRAC gate findings on the host (mutex-guarded, like Set-HostState).
    function Set-HostIdrac ([string]$HostName, $Info) {
        $m = New-Object System.Threading.Mutex($false, $MutexName)
        [void]$m.WaitOne()
        try {
            $s = Get-Content -Raw $StatePath | ConvertFrom-Json
            $h = $s.Clusters.$ClusterKey.Hosts.$HostName
            $h.IdracIp           = $Info.Address
            $h.CurrentSysProfile = $Info.CurrentSysProfile
            $h.StagedSysProfile  = $Info.StagedSysProfile
            $h.PendingReboot     = $Info.PendingReboot
            $h.UpdatedAt         = (Get-Date).ToString('o')
            $tmp = "$StatePath.tmp.$PID"
            $s | ConvertTo-Json -Depth 10 | Set-Content $tmp -Encoding UTF8
            Move-Item $tmp $StatePath -Force
        } finally { $m.ReleaseMutex(); $m.Dispose() }
    }

    # --- iDRAC Redfish helpers (embedded so this script is self-contained) ---
    function Invoke-Redfish {
        param([string]$Uri, [pscredential]$Credential, [int]$TimeoutSec = 30)
        $headers = @{}
        if ($Credential) {
            $pw = $Credential.GetNetworkCredential().Password
            $b  = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes("$($Credential.UserName):$pw"))
            $headers['Authorization'] = "Basic $b"
        }
        $p = @{ Uri = $Uri; Headers = $headers; TimeoutSec = $TimeoutSec; ErrorAction = 'Stop' }
        if ($PSVersionTable.PSVersion.Major -ge 6) {
            Invoke-RestMethod @p -SkipCertificateCheck
        } else {
            $old = [System.Net.ServicePointManager]::ServerCertificateValidationCallback
            [System.Net.ServicePointManager]::ServerCertificateValidationCallback = { $true }
            try {
                [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
                Invoke-RestMethod @p
            } finally {
                [System.Net.ServicePointManager]::ServerCertificateValidationCallback = $old
            }
        }
    }
    # Fast TCP reachability check so an unreachable iDRAC (firewall / no route /
    # not on the iDRAC network) fails in seconds, not after the HTTP timeout.
    function Test-TcpPort ([string]$Address, [int]$Port, [int]$TimeoutMs = 5000) {
        $client = New-Object System.Net.Sockets.TcpClient
        try {
            $iar = $client.BeginConnect($Address, $Port, $null, $null)
            if (-not $iar.AsyncWaitHandle.WaitOne($TimeoutMs)) { return $false }
            $client.EndConnect($iar)
            return $true
        } catch { return $false } finally { $client.Dispose() }
    }
    # Query an iDRAC over Redfish: current/staged system profile + scheduled
    # (pending-reboot) jobs. PendingReboot = staged BIOS attrs OR a scheduled job.
    # Always returns an info object; .Reachable is false if it can't be contacted.
    function Get-IdracStagedInfo {
        param(
            [string]$Address, [pscredential]$Credential, [int]$Port = 443,
            [string]$Scheme = 'https', [int]$TimeoutSec = 30, [int]$ConnectTimeoutMs = 5000
        )
        $origin = "{0}://{1}:{2}" -f $Scheme, $Address, $Port
        $base   = "$origin/redfish/v1"
        $res = [ordered]@{
            Address = $Address; Reachable = $false; CurrentSysProfile = $null
            StagedSysProfile = $null; StagedAttributeCount = 0; ScheduledJobIds = @()
            PendingReboot = $false; Error = $null
        }
        if (-not (Test-TcpPort $Address $Port $ConnectTimeoutMs)) {
            $res.Error = "cannot reach $Address on port $Port (no route / firewall / iDRAC down)"
            return [pscustomobject]$res
        }
        try {
            $bios = Invoke-Redfish "$base/Systems/System.Embedded.1/Bios" $Credential $TimeoutSec
            $res.Reachable = $true
            if ($bios.Attributes) { $res.CurrentSysProfile = [string]$bios.Attributes.SysProfile }
            try {
                $set = Invoke-Redfish "$base/Systems/System.Embedded.1/Bios/Settings" $Credential $TimeoutSec
                if ($set.Attributes) {
                    $res.StagedAttributeCount = @($set.Attributes.PSObject.Properties).Count
                    if ($set.Attributes.PSObject.Properties['SysProfile']) { $res.StagedSysProfile = [string]$set.Attributes.SysProfile }
                }
            } catch { }
            $sched = New-Object System.Collections.Generic.List[string]
            foreach ($coll in @("$base/Managers/iDRAC.Embedded.1/Oem/Dell/Jobs", "$base/JobService/Jobs")) {
                try {
                    $jc = Invoke-Redfish $coll $Credential $TimeoutSec
                    foreach ($m in @($jc.Members)) {
                        $j = if ($m.PSObject.Properties['JobState']) { $m }
                             else {
                                 $id = [string]$m.'@odata.id'
                                 try { Invoke-Redfish ($origin + $id) $Credential $TimeoutSec } catch { $null }
                             }
                        if ($j -and ([string]$j.JobState) -in @('Scheduled','New','Downloaded','Scheduling')) { $sched.Add([string]$j.Id) }
                    }
                    break
                } catch { }
            }
            $res.ScheduledJobIds = $sched.ToArray()
            $res.PendingReboot   = ($res.StagedAttributeCount -gt 0) -or ($sched.Count -gt 0)
        } catch {
            $res.Error = $_.Exception.Message
        }
        [pscustomobject]$res
    }

    # Resolve the host's iDRAC/BMC IP via ESXCLI and ask Redfish whether a config
    # change is staged and waiting for a reboot. Returns the info object (with
    # .Reachable / .PendingReboot) or $null if the BMC IP can't be determined.
    # Resolve the host's iDRAC/BMC IP via ESXCLI and ask Redfish whether a config
    # change is staged and waiting for a reboot. ALWAYS returns one info object
    # and never writes to the pipeline (Write-Log emits output, which would be
    # captured into the caller's variable and corrupt the result). .Reachable is
    # false if the IP can't be read or the iDRAC can't be contacted; .NoIp marks
    # the "couldn't read the BMC IP from the host" case specifically.
    function Get-HostStaged ($VMHost) {
        $ip = $null
        try { $ip = [string]((Get-EsxCli -VMHost $VMHost -V2).hardware.ipmi.bmc.get.Invoke()).IPv4Address } catch { }
        # Require a well-formed, in-range (0-255 per octet) IPv4 that isn't the
        # unconfigured 0.0.0.0. A malformed address is treated as "no IP" so it
        # surfaces clearly here rather than as a confusing connect failure later.
        $validIp = ($ip -match '^\d{1,3}(\.\d{1,3}){3}$') -and
                   -not (($ip -split '\.') | Where-Object { [int]$_ -gt 255 })
        if (-not $validIp -or $ip -eq '0.0.0.0') {
            return [pscustomobject]@{
                Address = $null; Reachable = $false; NoIp = $true
                CurrentSysProfile = $null; StagedSysProfile = $null; StagedAttributeCount = 0
                ScheduledJobIds = @(); PendingReboot = $false
                Error = 'Could not read the iDRAC/BMC IP from the host via ESXCLI'
            }
        }
        $info = Get-IdracStagedInfo -Address $ip -Credential $IdracCredential -Port $IdracPort
        $info | Add-Member -NotePropertyName NoIp -NotePropertyValue $false -Force
        $info
    }

    function Get-ResyncBytes {
        $cl = Get-Cluster -Name $ClusterName
        try {
            return [long](Get-VsanResyncingOverview -Cluster $cl -ErrorAction Stop).TotalBytesToSync
        } catch {
            $c = Get-VsanResyncingComponent -Cluster $cl -ErrorAction SilentlyContinue
            if ($null -eq $c) { return 0 }
            return [long](($c | Measure-Object BytesLeftToResync -Sum).Sum)
        }
    }

    function Test-MMPrecheck ([string]$HostName) {
        # vSAN Data Migration Pre-check (the "what if" from the UI), via
        # VsanPerformResourceCheck / VsanGetResourceCheckStatus.
        # Rule: green = go. Inaccessible objects = stop, even if the host
        # technically CAN enter MM. Red = stop. Yellow with only
        # non-compliant objects = go (expected under EnsureAccessibility)
        # unless -StrictPrecheck.
        $cl = Get-Cluster -Name $ClusterName
        if (-not $cl.VsanEnabled) { Write-Log 'Pre-check: non-vSAN cluster, skipping'; return }

        $actionMap = @{ EnsureAccessibility = 'ensureObjectAccessibility'
                        Full                = 'evacuateAllData'
                        NoDataMigration     = 'noAction' }
        # --- Gather phase: run the what-if. Only the resource-check API calls
        # live in this try. If they're unavailable (older vSAN builds) we fall
        # back to evacuation-plan feasibility and return. The pass/fail DECISION
        # runs after this block, so Fail() can never be caught here - no need
        # for the old, fragile "does the message contain '[' ?" heuristic.
        $result = $null
        try {
            $rcs = Get-VsanView -Id 'VsanResourceCheckSystem-vsan-cluster-resource-check-system'
            $moref = $cl.ExtensionData.MoRef
            $vmh = Get-VMHost -Name $HostName
            $uuid = ($vmh.ExtensionData.Runtime.VsanRuntimeInfo.MembershipList |
                     Where-Object { $_.Hostname -eq $vmh.Name.Split('.')[0] -or $_.Hostname -eq $vmh.Name }).NodeUuid
            if (-not $uuid) { throw 'Could not resolve host vSAN node UUID' }

            $vsanMode = New-Object VMware.Vim.VsanHostDecommissionMode
            $vsanMode.ObjectAction = $actionMap[$VsanMigrationMode]
            $maintSpec = New-Object VMware.Vim.HostMaintenanceSpec
            $maintSpec.VsanMode = $vsanMode
            $spec = New-Object VMware.Vsan.Views.VsanResourceCheckSpec
            $spec.Operation = 'EnterMaintenanceMode'
            $spec.Entities = @($uuid)
            $spec.MaintenanceSpec = $maintSpec

            Write-Log "Pre-check: running data migration what-if ($VsanMigrationMode) for $HostName"
            $task = $rcs.VsanPerformResourceCheck($spec, $moref)
            Get-Task -Id ("Task-$($task.Value)") | Wait-Task | Out-Null
            $result = ($rcs.VsanGetResourceCheckStatus($spec, $moref)).Result
        } catch {
            # Older vSAN builds: fall back to evacuation plan feasibility.
            Write-Log "Pre-check API unavailable ($($_.Exception.Message)); falling back to Get-VsanEvacuationPlan" 'WARN'
            $plan = Get-VsanEvacuationPlan -Entity (Get-VMHost -Name $HostName) `
                -EvacuationMode $VsanMigrationMode -ErrorAction Stop
            if (-not $plan) { Fail $HostName "Evacuation plan says $HostName cannot be evacuated in $VsanMigrationMode mode" }
            Write-Log 'Pre-check (fallback): evacuation plan is feasible'
            return
        }

        # --- Decision phase (outside the try; see the Rule in the header).
        $status = [string]$result.Status
        Write-Log "Pre-check: status=$status"

        # Hunt for any inaccessible-object indicators defensively, since the
        # result schema varies slightly across vSAN versions.
        $inaccessible = @()
        foreach ($p in $result.PSObject.Properties) {
            if ($p.Name -match 'inaccessible' -and $p.Value) { $inaccessible += $p.Value }
        }

        if ($status -match 'red') {
            Fail $HostName "Pre-check RED: $HostName cannot safely enter maintenance mode"
        }
        if ($inaccessible.Count -gt 0) {
            Fail $HostName "Pre-check: $HostName can enter MM but $($inaccessible.Count) object(s) would become INACCESSIBLE. Stopping."
        }
        if ($status -notmatch 'green') {
            if ($StrictPrecheck) {
                Fail $HostName "Pre-check not green (status=$status) and -StrictPrecheck is set"
            }
            Write-Log "Pre-check: status=$status with no inaccessible objects (likely non-compliant only, expected under $VsanMigrationMode); proceeding" 'WARN'
        } else {
            Write-Log 'Pre-check: GREEN, safe to proceed'
        }
    }

    function Test-VsanGate ([string]$HostName, [string]$phase) {
        $cl = Get-Cluster -Name $ClusterName
        if (-not $cl.VsanEnabled) { Write-Log "$phase : non-vSAN cluster, skipping vSAN gates"; return }
        $deadline = (Get-Date).AddMinutes($ResyncTimeoutMin); $bytes = 1
        do {
            $bytes = Get-ResyncBytes
            if ($bytes -eq 0) { break }
            Write-Log ("$phase : resync {0:N1} GB remaining" -f ($bytes/1GB))
            Set-HostState $HostName 'Validating' ("resync {0:N1} GB remaining" -f ($bytes/1GB))
            Start-Sleep -Seconds 60
        } while ((Get-Date) -lt $deadline)
        if ($bytes -gt 0) { Fail $HostName "$phase : vSAN resync did not drain in $ResyncTimeoutMin min" }
        $health = Test-VsanClusterHealth -Cluster $cl
        $bad = $health.Groups | Where-Object {
            $_.GroupHealth -eq 'red' -or ($FailOnYellow -and $_.GroupHealth -eq 'yellow') }
        if ($bad) {
            $names = ($bad | ForEach-Object { "$($_.GroupName)=$($_.GroupHealth)" }) -join ', '
            Fail $HostName "$phase : vSAN health gate failed: $names"
        }
        Write-Log "$phase : vSAN gates passed (overall $($health.OverallHealth))"
    }

    # --- body ---
    # Start-Job runs this in a fresh session where $ErrorActionPreference is
    # 'Continue' by default - the launcher's 'Stop' does NOT carry over. Set it
    # here so a failed PowerCLI cmdlet (evacuation, reboot, MM toggle) becomes a
    # terminating error caught by the per-host handler below, instead of the
    # worker silently blundering on (e.g. "rebooting" a host that never drained).
    $ErrorActionPreference = 'Stop'
    Import-Module VMware.PowerCLI 3>$null 6>$null | Out-Null   # hide CEIP/welcome/deprecated noise
    Set-PowerCLIConfiguration -InvalidCertificateAction Ignore -Confirm:$false -Scope Session | Out-Null
    if ($Cred) { Connect-VIServer -Server $vCenter -Port $Port -Credential $Cred | Out-Null }
    else       { Connect-VIServer -Server $vCenter -Port $Port | Out-Null }   # SSPI, same Windows user as launcher
    Set-ClusterState 'Running'
    Write-Log "Connected. WhatIf=$WhatIfMode RunStart=$RunStartTime"

    $stateNow = Get-Content -Raw $StatePath | ConvertFrom-Json
    $hostNames = $stateNow.Clusters.$ClusterKey.Hosts.PSObject.Properties.Name
    # Normalize to UTC. vSphere BootTime is UTC, but RunStartTime parses to a
    # Local DateTime; PowerShell's -gt compares ticks and ignores DateTimeKind,
    # so mixing the two skews every boot-time test by the host's UTC offset.
    $runStart = ([datetimeoffset]$RunStartTime).UtcDateTime

    foreach ($hName in $hostNames) {
      try {
        $hState = (Get-Content -Raw $StatePath | ConvertFrom-Json).Clusters.$ClusterKey.Hosts.$hName
        if ($hState.Status -eq 'Done') { Write-Log "$hName already Done, skipping"; continue }

        Write-Log "===== $hName ====="
        $h = Get-VMHost -Name $hName

        # Validate connectivity FIRST: a NotResponding/Disconnected host reports a
        # null BootTime, so reading it before this check would throw a confusing
        # null-reference error instead of this clear one.
        if ($h.ConnectionState -notin 'Connected','Maintenance') {
            Fail $hName "$hName is '$($h.ConnectionState)', expected Connected/Maintenance"
        }

        # Connected/Maintenance hosts always have a valid BootTime here.
        $bootTime = $h.ExtensionData.Runtime.BootTime.ToUniversalTime()

        # Idempotency: if the host already booted after run start, do not
        # reboot it again. Validate it and move on. (Both sides are UTC.)
        $alreadyRebooted = ($bootTime -gt $runStart)
        if ($alreadyRebooted) {
            Write-Log "$hName boot time $bootTime is after run start; skipping reboot, validating only"
        }

        # Hosts already in MM before the run began: no pre-check, no
        # evacuation, just reboot, and leave them in MM afterward since
        # something or someone else put them there.
        #
        # This is read from the journaled run-start state, NOT the host's
        # live state, on purpose. On a -Resume after a crash mid-evacuation,
        # a host we ourselves moved into MM would otherwise be misread as
        # "pre-existing MM" and wrongly left offline. The journaled flag is
        # the true invariant for the whole run.
        $wasInMM = [bool]$hState.InMaintenanceAtStart

        if (-not $alreadyRebooted) {
            # iDRAC gate: only reboot if the host has a staged change waiting for
            # a reboot. A host with nothing staged - or an iDRAC we can't read -
            # is Skipped and left running (we never reboot on uncertainty).
            if ($RebootOnlyIfStaged) {
                $idrac = Get-HostStaged $h
                Set-HostIdrac $hName $idrac
                if (-not $idrac.Reachable) {
                    # Can't confirm staged state -> never reboot on uncertainty.
                    $why = if ($idrac.NoIp) { 'could not read the iDRAC IP from the host (ESXCLI)' }
                           else            { "could not connect to iDRAC $($idrac.Address)" }
                    Set-HostState $hName 'Skipped' "iDRAC check failed - $why. Check the iDRAC firewall / ensure you are running from a jump box on the iDRAC network. NOT rebooting."
                    Write-Log "$hName : $why ($($idrac.Error)); skipping (gate)" 'WARN'; continue
                }
                if (-not $idrac.PendingReboot) {
                    Set-HostState $hName 'Skipped' "iDRAC: nothing staged (system profile $($idrac.CurrentSysProfile)); no reboot needed"
                    Write-Log "$hName : nothing staged on iDRAC $($idrac.Address); skipping"; continue
                }
                $jobTxt = if ($idrac.ScheduledJobIds) { "; jobs $($idrac.ScheduledJobIds -join ',')" } else { '' }
                Write-Log "$hName : iDRAC staged change pending (profile $($idrac.CurrentSysProfile) -> $($idrac.StagedSysProfile)$jobTxt); proceeding with reboot"
            }
            if ($wasInMM) {
                Write-Log "$hName is already in maintenance mode; rebooting directly, will leave in MM"
            } else {
                Test-VsanGate $hName 'Pre-reboot'
                Test-MMPrecheck $hName          # vSAN what-if gate
            }
            if ($WhatIfMode) {
                Write-Log "WHATIF: would reboot $hName (wasInMM=$wasInMM)"
                Set-HostState $hName 'Done' 'WhatIf: simulated'
                continue
            }
            $isVsan = (Get-Cluster -Name $ClusterName).VsanEnabled
            if (-not $wasInMM) {
                Set-HostState $hName 'EnteringMM' "evacuating ($VsanMigrationMode)"
                Write-Log "Entering maintenance mode"
                if ($isVsan) {
                    Set-VMHost -VMHost $h -State Maintenance -Evacuate:$true `
                        -VsanDataMigrationMode $VsanMigrationMode -Confirm:$false | Out-Null
                } else {
                    Set-VMHost -VMHost $h -State Maintenance -Evacuate:$true -Confirm:$false | Out-Null
                }
            }
            Set-HostState $hName 'Rebooting' "timeout $RebootTimeoutMin min"
            Write-Log "Rebooting (staged BIOS apply may extend POST)"
            # The host is in Maintenance when we issue the reboot, so we can't
            # just wait for ConnectionState=Maintenance to declare it "back" -
            # it already is. Capture the current boot time and require it to
            # advance, which only happens after a real power cycle.
            $preRebootBoot = $h.ExtensionData.Runtime.BootTime.ToUniversalTime()
            Restart-VMHost -VMHost $h -Confirm:$false | Out-Null
            Start-Sleep -Seconds 60   # let vCenter notice the host go NotResponding
            $deadline = (Get-Date).AddMinutes($RebootTimeoutMin)
            $rebooted = $false
            do {
                Start-Sleep -Seconds 30
                $h = Get-VMHost -Name $hName
                # While the host is down/NotResponding, PowerCLI reports a null
                # BootTime - guard so calling .ToUniversalTime() doesn't throw
                # and spuriously fail the host (it's just mid-reboot).
                $rt = $h.ExtensionData.Runtime.BootTime
                $newBoot = if ($rt) { $rt.ToUniversalTime() } else { $null }
                Write-Log "Waiting... state=$($h.ConnectionState) boot=$newBoot"
                # Back = reconnected in Maintenance AND boot time moved forward.
                $rebooted = ($h.ConnectionState -eq 'Maintenance' -and $newBoot -and $newBoot -gt $preRebootBoot)
            } while (-not $rebooted -and (Get-Date) -lt $deadline)
            if (-not $rebooted) {
                Fail $hName "$hName did not return in $RebootTimeoutMin min (state=$($h.ConnectionState)). Check iDRAC."
            }
            Write-Log "$hName is back (booted $newBoot)"
        }

        # Validation path (normal flow and resume-after-crash flow converge here)
        if (-not $WhatIfMode) {
            if ($wasInMM) {
                # Leave as found. Skip vSAN gates: cluster health is
                # expected to be degraded with a host parked in MM.
                $bt = (Get-VMHost -Name $hName).ExtensionData.Runtime.BootTime.ToUniversalTime().ToString('o')
                Set-HostState $hName 'Done' 'rebooted; left in maintenance mode as found' $bt
                Write-Log "$hName rebooted and left in maintenance mode"
                continue
            }
            $h = Get-VMHost -Name $hName
            if ($h.ConnectionState -eq 'Maintenance') {
                Set-VMHost -VMHost $h -State Connected -Confirm:$false | Out-Null
                Write-Log "Exited maintenance mode"
            }
            Set-HostState $hName 'Validating' 'post-reboot gates'
            Start-Sleep -Seconds 30
            Test-VsanGate $hName 'Post-reboot'
        }
        $bt = (Get-VMHost -Name $hName).ExtensionData.Runtime.BootTime.ToUniversalTime().ToString('o')
        Set-HostState $hName 'Done' "boot $bt" $bt
        Write-Log "$hName complete and healthy"
      } catch {
        # Any error on this host halts its cluster. Fail() already records the
        # host Failed + cluster Halted; for an unexpected exception that did NOT
        # go through Fail() (e.g. a raw PowerCLI cmdlet failure), record it here
        # so state stays consistent - no host left stuck in EnteringMM/Rebooting.
        # Then stop the worker; the cluster stays Halted because the
        # Set-ClusterState 'Complete' below is skipped.
        $cur = (Get-Content -Raw $StatePath | ConvertFrom-Json).Clusters.$ClusterKey.Hosts.$hName.Status
        if ($cur -ne 'Failed') {
            Write-Log "Unexpected error on $hName : $($_.Exception.Message)" 'FAIL'
            Set-HostState $hName 'Failed' $_.Exception.Message
        }
        throw
      }
    }

    Set-ClusterState 'Complete'
    Write-Log "===== Cluster $ClusterKey COMPLETE ====="
    Disconnect-VIServer -Server $vCenter -Confirm:$false
}
# endregion

# =====================================================================
# region Launcher + live reporting loop
# =====================================================================
$runState = Read-State $StatePath
$runStartTime = $runState.StartTime

# Clusters to launch are whatever the resolved/journaled state contains - keyed
# by "vCenter / cluster". Capture each key's vCenter and real cluster name so
# the worker connects to the right vCenter and queries the right cluster.
$clusterKeys = $runState.Clusters.PSObject.Properties.Name
$clusterInfo = @{}
foreach ($k in $clusterKeys) {
    $clusterInfo[$k] = @{ VCenter = $runState.Clusters.$k.VCenter; ClusterName = $runState.Clusters.$k.ClusterName }
}

# -AllClustersAtOnce removes the throttle when you don't know (or don't want to
# pick) a number: the effective limit becomes the cluster count, so every
# cluster launches immediately and nothing queues.
if ($AllClustersAtOnce) {
    $MaxParallelClusters = [Math]::Max(1, @($clusterKeys).Count)
    Write-Host "AllClustersAtOnce: launching all $MaxParallelClusters cluster job(s) with no throttle." -ForegroundColor Yellow
    if ($MaxParallelClusters -gt 32) {
        Write-Warning "$MaxParallelClusters concurrent cluster jobs - each is a PowerCLI process + vCenter session. Make sure the jump box and vCenter(s) can handle that."
    }
}

# Throttle the fan-out: at most -MaxParallelClusters jobs run at once. Each is
# a separate process with its own PowerCLI import and vCenter session, so an
# unbounded launch across many clusters can overwhelm the jump box and hit
# vCenter session limits. Extra clusters wait in a queue and start as slots
# free up (see Start-PendingClusters, called from the reporting loop).
$pending = [System.Collections.Generic.Queue[string]]::new()
foreach ($k in $clusterKeys) { $pending.Enqueue($k) }
$jobs = [System.Collections.Generic.List[object]]::new()

function Start-ClusterJob ([string]$key) {
    $info = $clusterInfo[$key]
    $jobName = 'Reboot_' + ($key -replace '[^\w.-]+','_')
    Start-Job -Name $jobName -ScriptBlock $clusterWorker -ArgumentList `
        $info.VCenter, $cred, $info.ClusterName, $key, $StatePath, $MutexName, $RebootTimeoutMin, `
        $ResyncTimeoutMin, $VsanMigrationMode, $FailOnYellow.IsPresent, `
        $StrictPrecheck.IsPresent, $WhatIfMode.IsPresent, $LogDir, $runStartTime, $Port, `
        $RebootOnlyIfStaged.IsPresent, $IdracCredential, $IdracPort
}
function Start-PendingClusters {
    while ($pending.Count -gt 0 -and
           @($jobs | Where-Object State -eq 'Running').Count -lt $MaxParallelClusters) {
        $jobs.Add((Start-ClusterJob $pending.Dequeue()))
    }
}

Write-Host "`nLaunching jobs (max $MaxParallelClusters parallel, $($pending.Count) cluster(s) queued). HTML: $ReportDir\status.html  Logs: $LogDir`n" -ForegroundColor Cyan
Start-PendingClusters

# Drain job output without letting one failed cluster kill the launcher.
# A worker that hits Fail throws, marking its job Failed; receiving that
# under $ErrorActionPreference='Stop' would otherwise abort this reporting
# loop and take down live updates and the summary for every OTHER cluster.
# We isolate each job so a halt stays scoped to its own cluster (which is
# already journaled to state by the worker's Set-HostState).
function Receive-JobSafe ($JobList) {
    foreach ($j in $JobList) {
        try {
            Receive-Job -Job $j -ErrorAction Stop | ForEach-Object { Write-Host $_ }
        } catch {
            Write-Host "[$($j.Name)] worker error: $($_.Exception.Message)" -ForegroundColor Red
        }
    }
}

$htmlOut = Join-Path $ReportDir 'status.html'
# Generate the page up front so it exists, then (optionally) open it directly in
# the default browser. The page carries a <meta http-equiv='refresh'> tag, so the
# browser re-reads the file on its own as the launcher rewrites it in place -- no
# web server (python -m http.server, etc.) is needed.
New-StatusHtml $StatePath $htmlOut
if ($OpenStatus) {
    try   { Start-Process $htmlOut; Write-Host "Opened live status page in your default browser." }
    catch { Write-Warning "Could not open status page automatically: $($_.Exception.Message). Open it manually: $htmlOut" }
}
$lastHash = ''
while (($jobs | Where-Object State -eq 'Running') -or $pending.Count -gt 0 -or $lastHash -eq '') {
    Receive-JobSafe $jobs
    Start-PendingClusters   # backfill freed slots from the queue
    # A read landing during the atomic state swap would throw under EAP=Stop
    # and kill this loop; treat a transient miss as "no change this tick".
    $hash = try { (Get-FileHash $StatePath -Algorithm MD5).Hash } catch { $lastHash }
    if ($hash -ne $lastHash) {
        New-StatusHtml $StatePath $htmlOut
        if ($PushToM365) { Push-StatusToExcel $StatePath }
        $lastHash = $hash
    }
    Start-Sleep -Seconds 5
}
Receive-JobSafe $jobs
New-StatusHtml $StatePath $htmlOut
if ($PushToM365) { Push-StatusToExcel $StatePath }

Write-Host "`n========== SUMMARY (run $RunId) ==========" -ForegroundColor Cyan
$final = Read-State $StatePath
foreach ($cName in $final.Clusters.PSObject.Properties.Name) {
    $c = $final.Clusters.$cName
    $hn      = $c.Hosts.PSObject.Properties.Name
    $total   = $hn.Count
    $done    = @($hn | Where-Object { $c.Hosts.$_.Status -eq 'Done' }).Count
    $skipped = @($hn | Where-Object { $c.Hosts.$_.Status -eq 'Skipped' }).Count
    $failed  = @($hn | Where-Object { $c.Hosts.$_.Status -eq 'Failed' }).Count
    $color = if ($c.Status -eq 'Complete') {'Green'} elseif ($c.Status -eq 'Halted') {'Red'} else {'Yellow'}
    # Skipped hosts (e.g. iDRAC gate: nothing staged) are an expected outcome,
    # so report them separately rather than letting them read as "not done".
    $extra = (@(
        $(if ($skipped) { "$skipped skipped" }),
        $(if ($failed)  { "$failed failed"  })
    ) | Where-Object { $_ }) -join ', '
    $line = "{0,-40} {1,-9} {2}/{3} done" -f $cName, $c.Status, $done, $total
    if ($extra) { $line += " ($extra)" }
    Write-Host $line -ForegroundColor $color
}
$jobs | Remove-Job -Force
Write-Host "Resume a halted run with:  -Resume -RunId $RunId"
Write-Host "Status page: $htmlOut"
if ($script:GraphWebUrl) { Write-Host "M365 workbook: $script:GraphWebUrl" }
Write-Host ''
# endregion
