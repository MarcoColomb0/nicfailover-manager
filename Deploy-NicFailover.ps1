<#
.SYNOPSIS
    Idempotent deployment script for NicFailover. Run this as a GPO Computer
    Startup Script (Computer Configuration > Policies > Windows Settings >
    Scripts > Startup). It must sit in the SAME folder as NicFailover.ps1
    and NicFailoverTask.xml (e.g. the SYSVOL scripts share), since it copies
    both siblings by relative path.

.NOTES
    Safe to re-run on every boot: only copies files if changed, and only
    re-registers the task if missing or outdated.
#>

$ErrorActionPreference = 'Stop'

$SourceDir = $PSScriptRoot
$TargetDir = 'C:\ProgramData\NicFailover'
$ScriptSrc = Join-Path $SourceDir 'NicFailover.ps1'
$ScriptDst = Join-Path $TargetDir 'NicFailover.ps1'
$TaskXmlSrc = Join-Path $SourceDir 'NicFailoverTask.xml'
$TaskName = 'NicFailover'

if (-not (Test-Path $TargetDir)) {
    New-Item -ItemType Directory -Path $TargetDir -Force | Out-Null
}

# Copy the logic script only if new/changed (hash compare)
$needsCopy = $true
if (Test-Path $ScriptDst) {
    $srcHash = (Get-FileHash $ScriptSrc -Algorithm SHA256).Hash
    $dstHash = (Get-FileHash $ScriptDst -Algorithm SHA256).Hash
    $needsCopy = ($srcHash -ne $dstHash)
}
if ($needsCopy) {
    Copy-Item -Path $ScriptSrc -Destination $ScriptDst -Force
}

# Register or refresh the scheduled task
$existingTask = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue

if (-not $existingTask) {
    schtasks.exe /Create /TN $TaskName /XML "$TaskXmlSrc" /F | Out-Null
} else {
    # Re-import to pick up any XML changes pushed via a later GPO update
    schtasks.exe /Create /TN $TaskName /XML "$TaskXmlSrc" /F | Out-Null
}

# Run it once immediately so machines get correct state right after deployment,
# without waiting for the next network event.
Start-ScheduledTask -TaskName $TaskName
