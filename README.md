# VMwareAutomation — vSAN-aware Rolling Reboot

`Invoke-RollingReboot.ps1` is a single, self-contained PowerShell orchestrator
for safely rebooting VMware ESXi hosts one at a time, cluster by cluster, with
vSAN-aware health gating, crash-safe resume, optional Dell iDRAC "staged change"
gating, a live HTML status page, and optional Microsoft 365 (Excel) reporting.

You give it a flat list of ESXi hostnames (or a CSV/JSON file). It resolves each
host to its vCenter and parent cluster, groups the work, and reboots **one host
at a time per cluster** — entering maintenance mode with vSAN data evacuation,
issuing the reboot, waiting for the host to come back (verified by a real boot
time advance), exiting maintenance mode, and re-checking cluster health before
moving on. Any failure halts that cluster while the others continue.

## Highlights

- **One host at a time, per cluster** — clusters run in parallel (bounded by
  `-MaxParallelClusters`, or all at once with `-AllClustersAtOnce`); hosts within
  a cluster are always serialized.
- **vSAN-aware** — evacuates data on entering maintenance mode and gates progress
  on cluster health before and after each reboot.
- **Multi-vCenter** — pass several vCenters; each host is auto-matched to the one
  that owns it. Ambiguous hostnames are rejected.
- **Only touches listed hosts** — other hosts in a cluster are left untouched.
- **Crash-safe resume** — all progress is journaled to an atomic JSON state file;
  `-Resume` continues exactly where a previous run left off.
- **Dell iDRAC staged-change gate** (optional, `-RebootOnlyIfStaged`) — looks up
  the BMC IP via ESXCLI, queries Redfish, and **only reboots a host that has a
  staged change waiting for a reboot**. A host whose iDRAC can't be reached is
  skipped and left running — it never reboots on uncertainty.
- **Live status page** (`-OpenStatus`) — a self-refreshing local HTML report you
  can open straight in a browser (no web server needed).
- **Optional Microsoft 365 reporting** (`-PushToM365`) — pushes live status to an
  Excel workbook in OneDrive via the Graph API (best-effort; auto-creates the
  workbook if you don't supply one).
- **Dry run** (`-WhatIfMode`) — evaluates every gate and reports what *would*
  happen (including reading iDRACs) without entering maintenance mode or
  rebooting anything.

## Requirements

- Windows PowerShell 5.1 or PowerShell 7+
- [VMware PowerCLI](https://developer.broadcom.com/powercli) (`Install-Module VMware.PowerCLI`) — the only required runtime dependency
- vCenter 7 or 8
- *(optional)* `MSAL.PS` for silent / Integrated Windows Auth to Microsoft 365 (otherwise device-code sign-in is used)
- *(optional, for the iDRAC gate)* network reachability to the hosts' Dell iDRACs (run from a jump box on the iDRAC network)

The Dell iDRAC Redfish client is **embedded** in the script — no extra module to install.

## Quick start

```powershell
# Dry run: list hosts, see what would happen, reboot nothing
.\Invoke-RollingReboot.ps1 -vCenter vcsa.lab.local `
    -VMHosts esx01.lab.local,esx02.lab.local,esx07.lab.local -WhatIfMode

# Real run across multiple vCenters (each host auto-matched to its vCenter)
.\Invoke-RollingReboot.ps1 -vCenter vc1.lab.local,vc2.lab.local `
    -VMHosts esx01.lab.local,esx14.lab.local,esx27.lab.local -AllClustersAtOnce

# Hosts (and optionally their vCenter) from a file
.\Invoke-RollingReboot.ps1 -InputFile .\hosts.csv -AllClustersAtOnce

# Only reboot hosts whose Dell iDRAC has a staged change pending; open the live page
.\Invoke-RollingReboot.ps1 -InputFile .\hosts.csv `
    -AllClustersAtOnce -RebootOnlyIfStaged -OpenStatus

# Resume an interrupted run
.\Invoke-RollingReboot.ps1 -vCenter vcsa.lab.local `
    -VMHosts esx01.lab.local,esx02.lab.local -Resume
```

Run `Get-Help .\Invoke-RollingReboot.ps1 -Full` for the complete parameter
reference and more examples.

## Input file formats

**CSV** — a `VMHost` column (required; `Host`/`Name` also accepted) and an
optional `vCenter` column per row:

```csv
VMHost,vCenter
esx01.lab.local,vc1.lab.local
esx02.lab.local,vc1.lab.local
esx10.lab.local,vc2.lab.local
```

**JSON** — list a vCenter once per group of hosts:

```json
[ { "vCenter": "vc1.lab.local", "VMHosts": ["esx01", "esx02"] },
  { "vCenter": "vc2.lab.local", "VMHosts": ["esx10"] } ]
```

If no vCenter is given for a host, it is auto-resolved across all connected
vCenters. The set of vCenters connected is the union of `-vCenter` and any
vCenter named in the file.

## Security

- Credentials live in process memory only. **Nothing is written to the state
  file, logs, or any file on disk.**
- The script **prompts** for the vCenter and iDRAC username/password so they
  never land in your shell history. For unattended automation you can pass a
  `PSCredential` object (`-Credential` / `-IdracCredential`) — never a plaintext
  password on the command line.
- The recorded invocation/resume command masks any supplied credential.

## How it reboots a host

1. *(optional)* Confirm the iDRAC has a staged change pending — otherwise skip.
2. Check vSAN cluster health (pre-reboot gate).
3. Enter maintenance mode, evacuating vSAN data.
4. Issue the reboot; capture the current boot time.
5. Wait for the host to reconnect **and** its boot time to advance (a real power
   cycle), up to `-RebootTimeoutMin`.
6. Exit maintenance mode.
7. Re-check vSAN cluster health (post-reboot gate) before moving to the next host.

A host found already in maintenance mode is rebooted in place and left in
maintenance mode as found.

## Testing

`Test-RollingReboot.ps1` is a test harness that runs the orchestrator against
[vcsim](https://github.com/vmware/govmomi/tree/main/vcsim) (the govmomi vCenter
simulator) — no real infrastructure required. It covers the WhatIf happy path,
resume idempotency, fail-fast/halt behavior, multi-vCenter resolution, CSV/JSON
input, and the iDRAC gate. `tools/mock_redfish_server.py` is a stdlib-only,
read-only Redfish mock for exercising the iDRAC path locally.

> Note: vcsim cannot perform real reboots or expose real vSAN/BMC APIs, so the
> reboot, vSAN health, and live iDRAC paths require real hardware to fully
> validate.

## License

[MIT](LICENSE)
