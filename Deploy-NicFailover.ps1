<#
.SYNOPSIS
    Idempotent deployment script for NicFailover. Run this as a GPO Computer
    Startup Script (Computer Configuration > Policies > Windows Settings >
    Scripts > Startup). It must sit in the SAME folder as NicFailover.ps1
    and NicFailoverTask.xml (e.g. the SYSVOL scripts share), since it copies
    both siblings by relative path.

.NOTES
    Safe to re-run on every boot: the logic script is copied only when its hash
    changes, and the scheduled task is re-registered unconditionally so XML
    changes pushed by a later GPO update are always picked up.

    Progress and failures are appended to the same log the logic script uses,
    C:\ProgramData\NicFailover\nicfailover.log, tagged [deploy]. Exits 1 on
    failure so the GPO reports a nonzero result instead of appearing to succeed.
#>

[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$SourceDir  = $PSScriptRoot
$TargetDir  = 'C:\ProgramData\NicFailover'
$ScriptSrc  = Join-Path $SourceDir 'NicFailover.ps1'
$ScriptDst  = Join-Path $TargetDir 'NicFailover.ps1'
$TaskXmlSrc = Join-Path $SourceDir 'NicFailoverTask.xml'
$TaskName   = 'NicFailover'
$LogFile    = Join-Path $TargetDir 'nicfailover.log'

function Write-DeployLog {
    param([string]$Message)
    $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $line = "$ts  [deploy] $Message"
    Write-Verbose $line
    # Never let logging itself break the deployment.
    try { $line | Out-File -FilePath $LogFile -Append -Encoding utf8 } catch { }
}

try {
    if (-not (Test-Path $TargetDir)) {
        New-Item -ItemType Directory -Path $TargetDir -Force | Out-Null
    }

    $identity = try { [Security.Principal.WindowsIdentity]::GetCurrent().Name } catch { 'unknown' }
    Write-DeployLog "Deployment starting from '$SourceDir' as '$identity'."

    # --- Preflight ---------------------------------------------------------
    # Registering a scheduled task and writing under C:\ProgramData both need
    # elevation. This is recorded as a WARNING and deliberately NOT enforced:
    # the run continues and Register-ScheduledTask below decides. Refusing here
    # would gate every deployment on this check being correct for SYSTEM, and a
    # false negative would break every client - a much worse failure than the
    # confusing error it is meant to pre-empt. Let the real operation arbitrate.
    $isElevated = try {
        (New-Object Security.Principal.WindowsPrincipal(
            [Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole(
                [Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { $false }

    if (-not $isElevated) {
        Write-DeployLog ("WARNING: '$identity' does not appear to hold administrative rights; " +
                         "task registration will probably fail. As a GPO Computer Startup Script this runs as " +
                         "NT AUTHORITY\SYSTEM - check the GPO is linked to the OU holding the COMPUTER objects " +
                         "and that the client has rebooted. To deploy by hand, use an elevated PowerShell session. " +
                         "Continuing anyway.")
    }

    foreach ($required in @($ScriptSrc, $TaskXmlSrc)) {
        if (-not (Test-Path $required)) {
            throw "Required source file not found: '$required'. Deploy-NicFailover.ps1 must sit in the same folder as NicFailover.ps1 and NicFailoverTask.xml."
        }
    }

    # Parse the task XML before handing it to the scheduler. A malformed edit or
    # a mismatched encoding declaration fails here with a clear message in the
    # log, rather than surfacing later as a confusing 'task does not exist'.
    $taskXml = New-Object System.Xml.XmlDocument
    try {
        $taskXml.Load($TaskXmlSrc)
    }
    catch {
        throw "'$TaskXmlSrc' is not valid XML: $($_.Exception.Message)"
    }

    # 'C:\ProgramData\NicFailover' is spelled out both here and in the task XML
    # with no shared source, so assert the two still agree before registering.
    $taskArgs = $taskXml.Task.Actions.Exec.Arguments
    if ($taskArgs -notlike "*$ScriptDst*") {
        throw "Task XML does not invoke '$ScriptDst' (arguments are: '$taskArgs'). The XML and this script's `$TargetDir have drifted apart."
    }

    # --- Stage the logic script -------------------------------------------
    $needsCopy = $true
    if (Test-Path $ScriptDst) {
        $srcHash = (Get-FileHash $ScriptSrc -Algorithm SHA256).Hash
        $dstHash = (Get-FileHash $ScriptDst -Algorithm SHA256).Hash
        $needsCopy = ($srcHash -ne $dstHash)
    }
    if ($needsCopy) {
        Copy-Item -Path $ScriptSrc -Destination $ScriptDst -Force
        Write-DeployLog "Copied NicFailover.ps1 to '$ScriptDst'."
    }
    else {
        Write-DeployLog "NicFailover.ps1 at '$ScriptDst' is already current; skipped copy."
    }

    # --- Register the scheduled task --------------------------------------
    # Register-ScheduledTask rather than schtasks.exe: $ErrorActionPreference
    # does not apply to native executables, so a schtasks failure was silently
    # swallowed by '| Out-Null' and only showed up as a misleading error from
    # Start-ScheduledTask below. -Force replaces any existing registration,
    # which also makes a 'does the task already exist' probe unnecessary.
    Register-ScheduledTask -TaskName $TaskName -Xml (Get-Content -Raw $TaskXmlSrc) -Force | Out-Null

    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction Stop
    Write-DeployLog "Registered scheduled task '$TaskName' (State: $($task.State))."

    # Run it once immediately so machines get correct state right after
    # deployment, without waiting for the next network event.
    Start-ScheduledTask -TaskName $TaskName
    Write-DeployLog "Triggered an immediate run. Deployment complete."
}
catch {
    Write-DeployLog "ERROR: $($_.Exception.Message)"
    exit 1
}
