# NicFailover - GPO Deployment

## Files

| File | Purpose |
|---|---|
| `NicFailover.ps1` | Logic: disables Wi-Fi when Ethernet has link, re-enables Wi-Fi when Ethernet is down |
| `NicFailoverTask.xml` | Scheduled Task definition (triggers: boot + network event + every 5 min) |
| `Deploy-NicFailover.ps1` | Idempotent script to run as a GPO Startup Script |

## Step 1 - Copy the files to SYSVOL

Put all 3 files in the **same folder**, e.g.:

```
\\<domain>\SYSVOL\<domain>\scripts\NicFailover\
    NicFailover.ps1
    NicFailoverTask.xml
    Deploy-NicFailover.ps1
```

They must stay together - `Deploy-NicFailover.ps1` looks for the other two files via `$PSScriptRoot` (its own folder).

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

Unplug/plug the Ethernet cable and confirm Wi-Fi gets disabled/re-enabled accordingly in the log.

## Rollback

To remove: disable/unlink the GPO, then on each client (or via a separate cleanup GPO/script):

```powershell
Unregister-ScheduledTask -TaskName NicFailover -Confirm:$false
Enable-NetAdapter -Name "Wi-Fi" -Confirm:$false   # re-enable manually if needed
Remove-Item C:\ProgramData\NicFailover -Recurse -Force
```
