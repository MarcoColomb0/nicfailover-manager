<#
.SYNOPSIS
    NIC Failover Manager - prevents simultaneous Ethernet + Wi-Fi connections
    to avoid double-licensing on NAC / connection-based licensed systems.

.DESCRIPTION
    Logic:
      - If any physical Ethernet adapter has link (Status = Up)   -> disable Wi-Fi
      - If no Ethernet adapter has link (all Down/Disconnected)   -> enable Wi-Fi
      - If no Ethernet adapter is present at all (undocked, USB
        NIC unplugged, driver removed)                            -> enable Wi-Fi
      - Ethernet is NEVER disabled by default (see -DisableEthernetWhenDown),
        because a disabled NIC stops generating link-up events, which would
        make it impossible to detect the cable being plugged back in.
      - For the same reason, an Ethernet adapter found administratively
        disabled is re-enabled so link state stays observable - unless
        -DisableEthernetWhenDown says otherwise.

.PARAMETER DisableEthernetWhenDown
    If set, also disables the Ethernet adapter when it has no link, and
    suppresses the automatic re-enable described above.
    WARNING: creates a detection blind spot - re-plugging the cable will not
    trigger anything because the disabled adapter can't report link state.
    Only use this if paired with a separate polling trigger (the scheduled
    task in NicFailoverTask.xml polls every 5 minutes, which covers this).

.NOTES
    Run as SYSTEM via Scheduled Task (see NicFailoverTask.xml).
    Safe to run repeatedly / concurrently-ish; each run re-evaluates full state.

    Structured as functions so the decision logic can be unit tested with
    Get-NetAdapter mocked (see NicFailover.Tests.ps1). Dot-sourcing this file
    defines the functions without running anything.
#>

[CmdletBinding()]
param(
    [switch]$DisableEthernetWhenDown
)

$ErrorActionPreference = 'Stop'
$LogDir  = 'C:\ProgramData\NicFailover'
$LogFile = Join-Path $LogDir 'nicfailover.log'

function Write-Log {
    param([string]$Message)
    $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    "$ts  $Message" | Out-File -FilePath $LogFile -Append -Encoding utf8
}

function Initialize-NicFailoverLog {
    if (-not (Test-Path $LogDir)) {
        New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
    }
    # Simple log rotation - keep it under ~2MB
    if ((Test-Path $LogFile) -and ((Get-Item $LogFile).Length -gt 2MB)) {
        Move-Item $LogFile "$LogFile.old" -Force
    }
}

# NOTE: -Physical alone is not enough. VMware (VMnet), Check Point VPN, and
# similar virtual adapters can report PhysicalMediaType '802.3' - identical
# to a real Ethernet NIC. The 'Virtual' property is the reliable signal
# (False for real hardware, True for VMware/VPN/Hyper-V/Bluetooth PAN/etc),
# so it's checked explicitly rather than relying only on -Physical.
function Get-EthernetAdapter {
    Get-NetAdapter -Physical | Where-Object {
        $_.PhysicalMediaType -eq '802.3' -and $_.Virtual -eq $false -and $_.Status -ne 'NotPresent'
    }
}

function Get-WifiAdapter {
    Get-NetAdapter -Physical | Where-Object {
        $_.PhysicalMediaType -like '*802.11*' -and $_.Virtual -eq $false -and $_.Status -ne 'NotPresent'
    }
}

function Invoke-NicFailover {
    [CmdletBinding()]
    param(
        [switch]$DisableEthernetWhenDown
    )

    Initialize-NicFailoverLog

    try {
        $ethAdapters  = @(Get-EthernetAdapter)
        $wifiAdapters = @(Get-WifiAdapter)

        if ($wifiAdapters.Count -eq 0) {
            Write-Log "No physical Wi-Fi adapter present. Nothing to do."
            return
        }

        # A disabled Ethernet NIC reports no link state at all, so bring it back
        # up first - otherwise a machine that was left with Ethernet disabled can
        # never again be detected as 'cable plugged in'. The adapter needs a few
        # seconds to negotiate, so this run will still see no link and enable
        # Wi-Fi; the next event/poll trigger settles the final state.
        if (-not $DisableEthernetWhenDown) {
            foreach ($eth in @($ethAdapters | Where-Object { $_.Status -eq 'Disabled' })) {
                Write-Log "Ethernet '$($eth.Name)' is disabled. Enabling it to keep link detection working."
                Enable-NetAdapter -Name $eth.Name -Confirm:$false
            }
        }

        $ethLinkUp = @($ethAdapters | Where-Object { $_.Status -eq 'Up' })

        if ($ethLinkUp.Count -gt 0) {
            # --- Ethernet has link: disable Wi-Fi ---
            foreach ($wifi in $wifiAdapters) {
                if ($wifi.Status -ne 'Disabled') {
                    Write-Log "Ethernet link UP on '$($ethLinkUp[0].Name)'. Disabling Wi-Fi '$($wifi.Name)'."
                    Disable-NetAdapter -Name $wifi.Name -Confirm:$false
                }
            }
        }
        else {
            # --- No Ethernet link: enable Wi-Fi, optionally disable Ethernet ---
            # This branch also covers 'no Ethernet adapter present at all'. That
            # case must NOT bail out early: on a docked laptop the dock's NIC
            # disappears on undock, and returning here would leave Wi-Fi disabled
            # with no way back online.
            if ($ethAdapters.Count -eq 0) {
                Write-Log "No physical Ethernet adapter present (undocked / NIC removed). Treating as no link."
            }

            foreach ($wifi in $wifiAdapters) {
                if ($wifi.Status -eq 'Disabled') {
                    Write-Log "No Ethernet link. Enabling Wi-Fi '$($wifi.Name)'."
                    Enable-NetAdapter -Name $wifi.Name -Confirm:$false
                }
            }

            if ($DisableEthernetWhenDown) {
                foreach ($eth in $ethAdapters) {
                    # Status (not AdminStatus) is what reports 'Disabled'.
                    # AdminStatus only ever yields Up/Down/Testing, so testing it
                    # against 'Disabled' was always true and re-issued
                    # Disable-NetAdapter on every poll.
                    if ($eth.Status -ne 'Disabled') {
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
}

# Only run when executed (-File / &), not when dot-sourced by the test suite.
if ($MyInvocation.InvocationName -ne '.') {
    Invoke-NicFailover -DisableEthernetWhenDown:$DisableEthernetWhenDown
}
