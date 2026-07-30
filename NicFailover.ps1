<#
.SYNOPSIS
    NIC Failover Manager - prevents simultaneous Ethernet + Wi-Fi connections
    to avoid double-licensing on NAC / connection-based licensed systems.

.DESCRIPTION
    Logic:
      - If any physical Ethernet adapter has link (Status = Up)   -> disable Wi-Fi
      - If no Ethernet adapter has link (all Down/Disconnected)   -> enable Wi-Fi
      - Ethernet is NEVER disabled by default (see -DisableEthernetWhenDown),
        because a disabled NIC stops generating link-up events, which would
        make it impossible to detect the cable being plugged back in.

.PARAMETER DisableEthernetWhenDown
    If set, also disables the Ethernet adapter when it has no link.
    WARNING: creates a detection blind spot - re-plugging the cable will not
    trigger anything because the disabled adapter can't report link state.
    Only use this if paired with a separate polling trigger (see deployment notes).

.NOTES
    Run as SYSTEM via Scheduled Task (see NicFailoverTask.xml).
    Safe to run repeatedly / concurrently-ish; each run re-evaluates full state.
#>

[CmdletBinding()]
param(
    [switch]$DisableEthernetWhenDown
)

$ErrorActionPreference = 'Stop'
$LogDir  = 'C:\ProgramData\NicFailover'
$LogFile = Join-Path $LogDir 'nicfailover.log'

if (-not (Test-Path $LogDir)) {
    New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
}

function Write-Log {
    param([string]$Message)
    $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    "$ts  $Message" | Out-File -FilePath $LogFile -Append -Encoding utf8
}

# Simple log rotation - keep it under ~2MB
if ((Test-Path $LogFile) -and ((Get-Item $LogFile).Length -gt 2MB)) {
    Move-Item $LogFile "$LogFile.old" -Force
}

try {
    # NOTE: -Physical alone is not enough. VMware (VMnet), Check Point VPN, and
    # similar virtual adapters can report PhysicalMediaType '802.3' - identical
    # to a real Ethernet NIC. The 'Virtual' property is the reliable signal
    # (False for real hardware, True for VMware/VPN/Hyper-V/Bluetooth PAN/etc),
    # so it's checked explicitly rather than relying only on -Physical.
    $ethAdapters = Get-NetAdapter -Physical | Where-Object {
        $_.PhysicalMediaType -eq '802.3' -and $_.Virtual -eq $false -and $_.Status -ne 'NotPresent'
    }
    $wifiAdapters = Get-NetAdapter -Physical | Where-Object {
        $_.PhysicalMediaType -like '*802.11*' -and $_.Virtual -eq $false -and $_.Status -ne 'NotPresent'
    }

    if (-not $ethAdapters) {
        Write-Log "No physical Ethernet adapter present. Nothing to do."
        return
    }
    if (-not $wifiAdapters) {
        Write-Log "No physical Wi-Fi adapter present. Nothing to do."
        return
    }

    $ethLinkUp = @($ethAdapters | Where-Object { $_.Status -eq 'Up' })

    if ($ethLinkUp.Count -gt 0) {
        # --- Ethernet has link: make sure Ethernet is enabled, Wi-Fi is disabled ---
        foreach ($eth in $ethLinkUp) {
            if ($eth.AdminStatus -eq 'Disabled') {
                Write-Log "Enabling Ethernet '$($eth.Name)' (has link)."
                Enable-NetAdapter -Name $eth.Name -Confirm:$false
            }
        }
        foreach ($wifi in $wifiAdapters) {
            if ($wifi.Status -ne 'Disabled') {
                Write-Log "Ethernet link UP on '$($ethLinkUp[0].Name)'. Disabling Wi-Fi '$($wifi.Name)'."
                Disable-NetAdapter -Name $wifi.Name -Confirm:$false
            }
        }
    }
    else {
        # --- No Ethernet link: enable Wi-Fi, optionally disable Ethernet ---
        foreach ($wifi in $wifiAdapters) {
            if ($wifi.Status -eq 'Disabled') {
                Write-Log "No Ethernet link. Enabling Wi-Fi '$($wifi.Name)'."
                Enable-NetAdapter -Name $wifi.Name -Confirm:$false
            }
        }

        if ($DisableEthernetWhenDown) {
            foreach ($eth in $ethAdapters) {
                if ($eth.AdminStatus -ne 'Disabled') {
                    Write-Log "No Ethernet link. Disabling Ethernet '$($eth.Name)' (DisableEthernetWhenDown set)."
                    Disable-NetAdapter -Name $eth.Name -Confirm:$false
                }
            }
        }
    }
}
catch {
    Write-Log "ERROR: $($_.Exception.Message)"
}
