<#
.SYNOPSIS
    NIC Failover Manager - prevents simultaneous Ethernet + Wi-Fi connections
    to avoid double-licensing on NAC / connection-based licensed systems.

.DESCRIPTION
    Logic:
      - If any physical Ethernet adapter has link (Status = Up)   -> disable Wi-Fi
      - Otherwise (no link, no cable, or no Ethernet adapter)     -> enable Wi-Fi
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
    task in NicFailoverTask.xml polls every minute, which covers this).

.NOTES
    Run as SYSTEM via Scheduled Task (see NicFailoverTask.xml).
    Safe to run repeatedly / concurrently-ish; each run re-evaluates full state.

    Structured as functions so the decision logic can be unit tested with
    Get-NetAdapter mocked (see NicFailover.Tests.ps1). Dot-sourcing this file
    defines the functions without running anything.

    ---------------------------------------------------------------------------
    IMPORTANT - how a DISABLED adapter reports itself
    ---------------------------------------------------------------------------
    Measured on real hardware, an administratively disabled Wi-Fi adapter
    reports:

        Status            : NotPresent      (NOT 'Disabled')
        AdminStatus       : Down
        ConnectorPresent  : False
        HardwareInterface : True
        PhysicalMediaType : Native 802.11   (preserved)
        Virtual           : False

    Three consequences drive the filtering below, and getting any of them
    wrong strands the machine with no connectivity at all:

      1. Get-NetAdapter -PHYSICAL DOES NOT RETURN IT. -Physical filters on
         ConnectorPresent, which goes False once the miniport driver unloads.
         So the adapter this script needs to re-enable is invisible to the very
         switch that looks like the right one. -Physical is NOT used here;
         HardwareInterface + Virtual are the stable discriminators instead.

      2. Status is 'NotPresent', not 'Disabled'. Filtering out NotPresent
         adapters therefore also discards every disabled adapter.

      3. 'Disabled' is not an AdminStatus value either - that enum is only
         Up / Down / Testing (IF-MIB ifAdminStatus). The correct test for
         "administratively disabled" is AdminStatus -eq 'Down'.

    There is deliberately NO early return on 'no Wi-Fi adapter found'. Any
    path that can skip the enable-Wi-Fi step risks leaving a machine offline
    with no way back, which is strictly worse than a redundant enable attempt.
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
    # Logging must never be the thing that breaks the run. A standard user has
    # no write access to a log directory created by SYSTEM, and an unhandled
    # throw here would replace a useful diagnostic with a stack trace.
    try { "$ts  $Message" | Out-File -FilePath $LogFile -Append -Encoding utf8 } catch { }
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

function Get-CurrentIdentityName {
    try { [Security.Principal.WindowsIdentity]::GetCurrent().Name } catch { 'unknown' }
}

# Enable-NetAdapter / Disable-NetAdapter require elevation. Under the scheduled
# task this is always true (the task runs as S-1-5-18), so a false here means
# the script is being run by hand and cannot change anything.
function Test-Elevated {
    try {
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
        (New-Object Security.Principal.WindowsPrincipal $identity).IsInRole(
            [Security.Principal.WindowsBuiltInRole]::Administrator)
    }
    catch { $false }
}

# Real, non-virtual hardware adapters, INCLUDING ones that are currently
# disabled. See the note in the header for why -Physical is not used and why
# NotPresent adapters are not filtered out.
#
# 'Virtual' remains the reliable way to reject VMware (VMnet), Check Point VPN,
# Hyper-V and Bluetooth PAN adapters, which can report PhysicalMediaType '802.3'
# identically to a real Ethernet NIC.
function Get-PhysicalNetAdapter {
    Get-NetAdapter | Where-Object {
        $_.HardwareInterface -eq $true -and $_.Virtual -eq $false
    }
}

function Get-EthernetAdapter {
    Get-PhysicalNetAdapter | Where-Object { $_.PhysicalMediaType -eq '802.3' }
}

function Get-WifiAdapter {
    Get-PhysicalNetAdapter | Where-Object { $_.PhysicalMediaType -like '*802.11*' }
}

# Administratively disabled. Not Status -eq 'Disabled' (a disabled adapter can
# report Status 'NotPresent'), and not AdminStatus -eq 'Disabled' (no such value).
function Test-AdapterDisabled {
    param($Adapter)
    $Adapter.AdminStatus -eq 'Down'
}

function Invoke-NicFailover {
    [CmdletBinding()]
    param(
        [switch]$DisableEthernetWhenDown
    )

    try {
        # Inside the try: as a standard user, creating the log directory under
        # C:\ProgramData can fail, and an escape here would abort the run before
        # anything could be recorded about why.
        Initialize-NicFailoverLog

        if (-not (Test-Elevated)) {
            Write-Log ("WARNING: not running elevated (identity: {0}). Enable/Disable-NetAdapter will be denied. " -f (Get-CurrentIdentityName) +
                       "This script is meant to run as SYSTEM via the NicFailover scheduled task, not by hand from a user session.")
        }

        $ethAdapters  = @(Get-EthernetAdapter)
        $wifiAdapters = @(Get-WifiAdapter)

        if ($ethAdapters.Count -eq 0 -and $wifiAdapters.Count -eq 0) {
            Write-Log "No physical Ethernet or Wi-Fi adapter found. Nothing to do."
            return
        }

        # Keep Ethernet observable: a disabled NIC reports no link state, so a
        # machine left with Ethernet disabled could never again be detected as
        # 'cable plugged in'. The adapter needs a few seconds to negotiate, so
        # this run still sees no link and enables Wi-Fi; the next event or poll
        # trigger settles the final state.
        if (-not $DisableEthernetWhenDown) {
            foreach ($eth in @($ethAdapters | Where-Object { Test-AdapterDisabled $_ })) {
                Write-Log "Ethernet '$($eth.Name)' is disabled. Enabling it to keep link detection working."
                Enable-NetAdapter -Name $eth.Name -Confirm:$false
            }
        }

        $ethLinkUp = @($ethAdapters | Where-Object { $_.Status -eq 'Up' })

        if ($ethLinkUp.Count -gt 0) {
            # --- Ethernet has link: disable Wi-Fi ---
            foreach ($wifi in @($wifiAdapters | Where-Object { -not (Test-AdapterDisabled $_) })) {
                Write-Log "Ethernet link UP on '$($ethLinkUp[0].Name)'. Disabling Wi-Fi '$($wifi.Name)'."
                Disable-NetAdapter -Name $wifi.Name -Confirm:$false
            }
        }
        else {
            # --- No Ethernet link: enable Wi-Fi, optionally disable Ethernet ---
            # Reached when the cable is out, when the Ethernet NIC is absent
            # (undocked), and at boot after shutting down with the cable in -
            # the case that used to leave Wi-Fi disabled indefinitely.
            if ($wifiAdapters.Count -eq 0) {
                Write-Log "No Ethernet link, but no Wi-Fi adapter was found to enable."
            }

            foreach ($wifi in @($wifiAdapters | Where-Object { Test-AdapterDisabled $_ })) {
                Write-Log "No Ethernet link. Enabling Wi-Fi '$($wifi.Name)'."
                Enable-NetAdapter -Name $wifi.Name -Confirm:$false
            }

            if ($DisableEthernetWhenDown) {
                foreach ($eth in @($ethAdapters | Where-Object { -not (Test-AdapterDisabled $_) })) {
                    Write-Log "No Ethernet link. Disabling Ethernet '$($eth.Name)' (DisableEthernetWhenDown set)."
                    Disable-NetAdapter -Name $eth.Name -Confirm:$false
                }
            }
        }
    }
    catch {
        # Record who we were. 'Access is denied' is meaningless without knowing
        # whether the run was SYSTEM or an unprivileged user session.
        Write-Log "ERROR (identity: $(Get-CurrentIdentityName)): $($_.Exception.Message)"
    }
}

# Only run when executed (-File / &), not when dot-sourced by the test suite.
if ($MyInvocation.InvocationName -ne '.') {
    Invoke-NicFailover -DisableEthernetWhenDown:$DisableEthernetWhenDown
}
