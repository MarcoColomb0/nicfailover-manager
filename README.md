# NicFailover - GPO Deployment

## Files

| File | Purpose |
|---|---|
| `NicFailover.ps1` | Logic: disables Wi-Fi when Ethernet has link, re-enables Wi-Fi when Ethernet is down |
| `NicFailoverTask.xml` | Scheduled Task definition (triggers: boot + network event + every minute) |
| `Deploy-NicFailover.ps1` | Idempotent script to run as a GPO Startup Script |
| `NicFailover.Tests.ps1` | Pester unit tests for the decision logic (`Get-NetAdapter` mocked) |
| `Deploy-NicFailover.Tests.ps1` | Pester tests for the deployment artifacts (task XML validity, path drift) |

Only the first three need to go to SYSVOL; the `*.Tests.ps1` files are for development.

## Step 1 - Copy the files to SYSVOL

Put all 3 files in the **same folder**, e.g.:

```
\\<domain>\SYSVOL\<domain>\scripts\NicFailover\
    NicFailover.ps1
    NicFailoverTask.xml
    Deploy-NicFailover.ps1
```

They must stay together - `Deploy-NicFailover.ps1` looks for the other two files via `$PSScriptRoot` (its own folder).

> **Copy `NicFailoverTask.xml` as a file - do not pipe it through PowerShell.**
> Task Scheduler requires that file to be UTF-16LE with a BOM. Use `Copy-Item`,
> `robocopy`, or Explorer:
>
> ```powershell
> Copy-Item .\NicFailoverTask.xml \\<domain>\SYSVOL\<domain>\scripts\NicFailover\
> ```
>
> `Get-Content ... | Out-File ...` or `... > file.xml` will **corrupt it**: in
> Windows PowerShell 5.1 those default to UTF-16 in some cases and UTF-8 in
> others, and any mismatch between the bytes and the `encoding=` declaration
> makes the import fail with `0x8004131A` *"the task XML is malformed"* /
> *"cannot switch to another encoding"* (`0xC00CE56F`).
>
> To verify a staged copy is intact:
>
> ```powershell
> $p = '\\<domain>\SYSVOL\<domain>\scripts\NicFailover\NicFailoverTask.xml'
> '{0:X2} {1:X2}' -f ([System.IO.File]::ReadAllBytes($p))[0..1]   # expect: FF FE
> $m = New-Object -ComObject MSXML2.DOMDocument.6.0; $m.async = $false
> if ($m.load($p)) { 'OK' } else { $m.parseError.reason }
> ```

## Step 2 - Create/edit the GPO

1. **Group Policy Management Console (GPMC)** -> create a new GPO (e.g. `NicFailover - Ethernet-WiFi Exclusivity`) or use an existing laptops GPO
2. Navigate to:
   `Computer Configuration > Policies > Windows Settings > Scripts (Startup/Shutdown)`
3. Double-click **Startup**
4. Go to the **PowerShell Scripts** tab -> **Add**
5. **Script Name**: browse to `Deploy-NicFailover.ps1` (the SYSVOL path above)
6. **Script Parameters**: leave empty
7. Apply

## Step 3 - Link the GPO

Link the GPO to the OU containing the laptop **computer objects** (not users - this is a Computer Startup Script, runs as SYSTEM at boot).

For staged rollout before going domain-wide: create a test OU with 2-3 laptops, or use **Security Filtering** / a **WMI Filter** on the GPO to scope it to a pilot group of computers.

## Step 4 - Force the update on test clients

```powershell
gpupdate /force
```

Then reboot the test laptop (the startup script only runs at boot, not on a live `gpupdate`).

## Step 5 - Verify on the client

After reboot, confirm the task is registered:

```powershell
Get-ScheduledTask -TaskName NicFailover
```

Tail the log:

```powershell
Get-Content C:\ProgramData\NicFailover\nicfailover.log -Tail 20 -Wait
```

Deployment steps are logged with a `[deploy]` tag, so a failed rollout is visible
here too. `Deploy-NicFailover.ps1` exits nonzero on failure and validates the task
XML before registering, so a malformed XML shows up as a clear log line rather
than a confusing "task does not exist" error later.

Unplug/plug the Ethernet cable and confirm Wi-Fi gets disabled/re-enabled accordingly in the log.

The script only logs when it actually changes something, so a run that finds the
machine already in the right state writes nothing. That is expected.

Also worth checking on a docked laptop: with Wi-Fi disabled by the script, undock
(or unplug the USB NIC) and confirm Wi-Fi comes back. The Ethernet adapter
disappears entirely in that case, which is handled explicitly.

## Energy Saver (Windows 11 24H2+)

Energy Saver defers Task Scheduler triggers unless the task meets **all three**
of Microsoft's documented conditions: it must not use `IdleSettings`, must not
use `MaintenanceSettings`, and must run under an interactive logon type
(`TASK_LOGON_INTERACTIVE_TOKEN` / `TASK_LOGON_GROUP`).

This task satisfies the first two, but **cannot satisfy the third**: changing
adapter state requires elevation, so it runs as SYSTEM. On a client where a
standard user is logged on, an interactive-token task could not enable or
disable an adapter at all. There is no task-level way around this.

Symptom: on very low battery the task appears dead, then runs the moment the
machine is plugged in. Triggers are *delayed*, not dropped.

`Deploy-NicFailover.ps1` therefore stops Energy Saver switching itself on, across
every power scheme. Both settings are needed on DC — the threshold alone leaves
the policy aggressive:

```powershell
powercfg /setdcvalueindex <scheme> SUB_ENERGYSAVER ESBATTTHRESHOLD 0  # % at which it self-enables; 0 = never (default 30)
powercfg /setdcvalueindex <scheme> SUB_ENERGYSAVER ESPOLICY        0  # 'User' instead of 'Aggressive'
```

Both settings are **hidden**, so `powercfg /q` shows the subgroup as empty —
use `/qh` to see or verify them.

Two limits worth knowing:

- It only stops **automatic** activation. A user can still enable Energy Saver
  by hand from Quick Settings, and Windows offers no supported way to block it.
- It is a **machine-wide power policy** and affects battery life for everyone
  using the device.

Skip it with `Deploy-NicFailover.ps1 -SkipEnergySaverPolicy`. The script probes
for `ESBATTTHRESHOLD` first and skips with a logged warning on builds that
predate Energy Saver, and never fails deployment if the change does not apply.

To check a client (note `/qh`, not `/q`):

```powershell
powercfg /qh SCHEME_CURRENT SUB_ENERGYSAVER
```

Expect `ESBATTTHRESHOLD` and `ESPOLICY` to both show a DC index of `0x00000000`.

## Tests

```powershell
Install-Module Pester -MinimumVersion 5.5 -Scope CurrentUser -Force -SkipPublisherCheck
Invoke-Pester
```

The logic tests mock `Get-NetAdapter`, so they touch no hardware and need no
elevation. Worth running under **Windows PowerShell 5.1** as well as 7, since the
scheduled task invokes `powershell.exe` (5.1):

```powershell
powershell.exe -NoProfile -Command "Invoke-Pester"
```

## Rollback

To remove: disable/unlink the GPO, then on each client (or via a separate cleanup GPO/script):

```powershell
Unregister-ScheduledTask -TaskName NicFailover -Confirm:$false

# Re-enable any Wi-Fi adapter the script left disabled. Discovered dynamically
# rather than assuming the name is "Wi-Fi", matching what the script itself does.
Get-NetAdapter -Physical |
    Where-Object {
        $_.PhysicalMediaType -like '*802.11*' -and
        -not $_.Virtual -and
        $_.Status -eq 'Disabled'
    } |
    Enable-NetAdapter -Confirm:$false

Remove-Item C:\ProgramData\NicFailover -Recurse -Force
```
