<#
    Unit tests for the NicFailover decision logic.

    NicFailover.ps1 is dot-sourced, which defines its functions without running
    anything (see the InvocationName guard at the bottom of that file).
    Get-NetAdapter is mocked, so the real adapter-selection filters are
    exercised but no hardware is touched.

    The fixtures below mirror property values MEASURED on real hardware. This
    matters: an earlier version of this suite modelled a disabled adapter as
    Status='Disabled' with ConnectorPresent unset, which never occurs. Every
    test passed while the script was in fact unable to see a disabled adapter
    at all, leaving machines with no connectivity. Fixtures that cannot occur
    in reality are worse than no tests, so keep these honest.

    Requires Pester 5:
        Install-Module Pester -MinimumVersion 5.5 -Scope CurrentUser -Force -SkipPublisherCheck
        Invoke-Pester
#>

BeforeAll {
    . (Join-Path $PSScriptRoot 'NicFailover.ps1')

    function New-Adapter {
        param(
            [string]$Name,
            [ValidateSet('Up', 'Disconnected', 'Disabled', 'NotPresent')]
            [string]$Status,
            [string]$MediaType = '802.3',
            [bool]$Virtual = $false,
            [bool]$HardwareInterface = $true
        )
        # Measured Get-NetAdapter behaviour:
        #   enabled + link     -> Status Up,           AdminStatus Up,   ConnectorPresent True
        #   enabled + no cable -> Status Disconnected, AdminStatus Up,   ConnectorPresent True
        #   disabled           -> Status NotPresent,   AdminStatus Down, ConnectorPresent False
        #                         (PhysicalMediaType is preserved while disabled)
        $disabled = $Status -in 'Disabled', 'NotPresent'
        [pscustomobject]@{
            Name              = $Name
            Status            = $Status
            AdminStatus       = if ($disabled) { 'Down' } else { 'Up' }
            PhysicalMediaType = $MediaType
            MediaType         = $MediaType
            Virtual           = $Virtual
            HardwareInterface = $HardwareInterface
            ConnectorPresent  = -not $disabled
        }
    }

    function New-Ethernet {
        param([string]$Status, [string]$Name = 'Ethernet')
        New-Adapter -Name $Name -Status $Status -MediaType '802.3'
    }

    function New-Wifi {
        param([string]$Status, [string]$Name = 'Wi-Fi')
        New-Adapter -Name $Name -Status $Status -MediaType 'Native 802.11'
    }

    # Exactly what a disabled Wi-Fi adapter reports on real hardware.
    function New-DisabledWifi {
        param([string]$Name = 'Wi-Fi')
        New-Wifi -Status 'NotPresent' -Name $Name
    }
}

Describe 'Invoke-NicFailover' {

    BeforeEach {
        Mock Write-Log {}
        Mock Initialize-NicFailoverLog {}
        Mock Enable-NetAdapter {}
        Mock Disable-NetAdapter {}
        # Under the scheduled task this is always true (runs as SYSTEM). Pinned
        # so results do not depend on how the suite itself was launched.
        Mock Test-Elevated { $true }
    }

    Context 'running without elevation' {

        It 'warns that adapter changes will be denied' {
            Mock Test-Elevated { $false }
            Mock Get-NetAdapter { @((New-Ethernet -Status 'Disconnected'), (New-DisabledWifi)) }

            Invoke-NicFailover

            Should -Invoke Write-Log -Times 1 -Exactly `
                -ParameterFilter { $Message -like 'WARNING: not running elevated*' }
        }

        It 'still attempts the work rather than bailing out' {
            # The warning is diagnostic only. Refusing to act would be worse:
            # the task itself runs as SYSTEM, where the check always passes.
            Mock Test-Elevated { $false }
            Mock Get-NetAdapter { @((New-Ethernet -Status 'Disconnected'), (New-DisabledWifi)) }

            Invoke-NicFailover

            Should -Invoke Enable-NetAdapter -Times 1 -Exactly `
                -ParameterFilter { $Name -eq 'Wi-Fi' }
        }

        It 'records the identity when an adapter change is denied' {
            Mock Test-Elevated { $false }
            Mock Get-NetAdapter { @((New-Ethernet -Status 'Disconnected'), (New-DisabledWifi)) }
            Mock Enable-NetAdapter { throw 'Access is denied.' }

            { Invoke-NicFailover } | Should -Not -Throw

            Should -Invoke Write-Log -Times 1 -Exactly `
                -ParameterFilter { $Message -like 'ERROR (identity: *Access is denied.*' }
        }
    }

    Context 'logging failures never break the run' {

        It 'survives a log directory it cannot create' {
            # A standard user has no write access to a SYSTEM-created folder.
            Mock Initialize-NicFailoverLog { throw 'Access to the path is denied.' }
            Mock Get-NetAdapter { @(New-DisabledWifi) }

            { Invoke-NicFailover } | Should -Not -Throw
        }
    }

    Context 'boot with the cable unplugged after shutting down with it plugged in' {

        It 'enables Wi-Fi that was left disabled (regression: machine had no connectivity)' {
            # The reported failure: shut down on Ethernet (so Wi-Fi got disabled),
            # boot with the cable out. Ethernet is Disconnected and Wi-Fi is
            # disabled, reporting Status NotPresent / AdminStatus Down. The old
            # filters discarded it twice over - once via -Physical
            # (ConnectorPresent False) and once via 'Status -ne NotPresent' - so
            # the script logged "No physical Wi-Fi adapter present. Nothing to
            # do." and left the machine offline.
            Mock Get-NetAdapter { @((New-Ethernet -Status 'Disconnected'), (New-DisabledWifi)) }

            Invoke-NicFailover

            Should -Invoke Enable-NetAdapter -Times 1 -Exactly `
                -ParameterFilter { $Name -eq 'Wi-Fi' }
        }

        It 'still enables Wi-Fi when the disabled adapter reports Status Disabled instead' {
            # Some drivers report 'Disabled' rather than 'NotPresent'. Both must work.
            Mock Get-NetAdapter { @((New-Ethernet -Status 'Disconnected'), (New-Wifi -Status 'Disabled')) }

            Invoke-NicFailover

            Should -Invoke Enable-NetAdapter -Times 1 -Exactly `
                -ParameterFilter { $Name -eq 'Wi-Fi' }
        }

        It 'enables Wi-Fi even when the Ethernet adapter is gone entirely (undocked)' {
            Mock Get-NetAdapter { @(New-DisabledWifi) }

            Invoke-NicFailover

            Should -Invoke Enable-NetAdapter -Times 1 -Exactly `
                -ParameterFilter { $Name -eq 'Wi-Fi' }
        }
    }

    Context 'Ethernet has link' {

        It 'disables Wi-Fi' {
            Mock Get-NetAdapter { @((New-Ethernet -Status 'Up'), (New-Wifi -Status 'Up')) }

            Invoke-NicFailover

            Should -Invoke Disable-NetAdapter -Times 1 -Exactly `
                -ParameterFilter { $Name -eq 'Wi-Fi' }
        }

        It 'does not re-disable Wi-Fi that is already disabled (idempotent)' {
            Mock Get-NetAdapter { @((New-Ethernet -Status 'Up'), (New-DisabledWifi)) }

            Invoke-NicFailover

            Should -Invoke Disable-NetAdapter -Times 0 -Exactly
            Should -Invoke Enable-NetAdapter  -Times 0 -Exactly
        }
    }

    Context 'Ethernet has no link' {

        It 'leaves an already-enabled Wi-Fi adapter alone' {
            Mock Get-NetAdapter { @((New-Ethernet -Status 'Disconnected'), (New-Wifi -Status 'Up')) }

            Invoke-NicFailover

            Should -Invoke Enable-NetAdapter  -Times 0 -Exactly
            Should -Invoke Disable-NetAdapter -Times 0 -Exactly
        }

        It 'enables Wi-Fi when the Ethernet adapter reports NotPresent' {
            Mock Get-NetAdapter { @((New-Ethernet -Status 'NotPresent'), (New-DisabledWifi)) }

            Invoke-NicFailover

            Should -Invoke Enable-NetAdapter -Times 1 -Exactly `
                -ParameterFilter { $Name -eq 'Wi-Fi' }
        }
    }

    Context 'virtual and non-hardware adapter filtering' {

        It 'does not treat a virtual 802.3 adapter as Ethernet' {
            # VMware VMnet and Check Point VPN adapters report PhysicalMediaType
            # '802.3' exactly like real hardware; only 'Virtual' distinguishes them.
            Mock Get-NetAdapter {
                @(
                    (New-Adapter -Name 'VMware Network Adapter VMnet1' -Status 'Up' -MediaType '802.3' -Virtual $true),
                    (New-Wifi -Status 'Up')
                )
            }

            Invoke-NicFailover

            Should -Invoke Disable-NetAdapter -Times 0 -Exactly
        }

        It 'ignores software adapters that are not hardware interfaces' {
            # Dropping -Physical means HardwareInterface has to carry that weight.
            Mock Get-NetAdapter {
                @(
                    (New-Adapter -Name 'Loopback' -Status 'Up' -MediaType '802.3' -HardwareInterface $false),
                    (New-Wifi -Status 'Up')
                )
            }

            Invoke-NicFailover

            Should -Invoke Disable-NetAdapter -Times 0 -Exactly
        }

        It 'does not treat a virtual 802.11 adapter as Wi-Fi' {
            Mock Get-NetAdapter {
                @(
                    (New-Ethernet -Status 'Up'),
                    (New-Adapter -Name 'Virtual Wi-Fi' -Status 'Up' -MediaType 'Native 802.11' -Virtual $true)
                )
            }

            Invoke-NicFailover

            Should -Invoke Disable-NetAdapter -Times 0 -Exactly
        }
    }

    Context 'no usable adapters' {

        It 'does nothing when there is no Ethernet and no Wi-Fi' {
            Mock Get-NetAdapter { @() }

            Invoke-NicFailover

            Should -Invoke Enable-NetAdapter  -Times 0 -Exactly
            Should -Invoke Disable-NetAdapter -Times 0 -Exactly
        }

        It 'does not fail when Ethernet has link but there is no Wi-Fi adapter' {
            Mock Get-NetAdapter { @(New-Ethernet -Status 'Up') }

            { Invoke-NicFailover } | Should -Not -Throw
            Should -Invoke Disable-NetAdapter -Times 0 -Exactly
        }
    }

    Context 'disabled Ethernet is re-enabled to keep link detection working' {

        It 'enables an Ethernet adapter found disabled' {
            Mock Get-NetAdapter { @((New-Ethernet -Status 'NotPresent'), (New-Wifi -Status 'Up')) }

            Invoke-NicFailover

            Should -Invoke Enable-NetAdapter -Times 1 -Exactly `
                -ParameterFilter { $Name -eq 'Ethernet' }
        }

        It 'leaves disabled Ethernet alone when -DisableEthernetWhenDown is set' {
            Mock Get-NetAdapter { @((New-Ethernet -Status 'NotPresent'), (New-Wifi -Status 'Up')) }

            Invoke-NicFailover -DisableEthernetWhenDown

            Should -Invoke Enable-NetAdapter -Times 0 -Exactly `
                -ParameterFilter { $Name -eq 'Ethernet' }
        }
    }

    Context '-DisableEthernetWhenDown' {

        It 'disables an Ethernet adapter that has no link' {
            Mock Get-NetAdapter { @((New-Ethernet -Status 'Disconnected'), (New-Wifi -Status 'Up')) }

            Invoke-NicFailover -DisableEthernetWhenDown

            Should -Invoke Disable-NetAdapter -Times 1 -Exactly `
                -ParameterFilter { $Name -eq 'Ethernet' }
        }

        It 'does not re-disable Ethernet that is already disabled' {
            # 'AdminStatus -ne Disabled' was always true, so every poll
            # re-issued Disable-NetAdapter and wrote a duplicate log line forever.
            Mock Get-NetAdapter { @((New-Ethernet -Status 'NotPresent'), (New-Wifi -Status 'Up')) }

            Invoke-NicFailover -DisableEthernetWhenDown

            Should -Invoke Disable-NetAdapter -Times 0 -Exactly `
                -ParameterFilter { $Name -eq 'Ethernet' }
        }
    }

    Context 'error handling' {

        It 'logs and swallows adapter enumeration failures' {
            Mock Get-NetAdapter { throw 'RPC server is unavailable' }

            { Invoke-NicFailover } | Should -Not -Throw

            Should -Invoke Write-Log -Times 1 -Exactly `
                -ParameterFilter { $Message -like 'ERROR (identity: *RPC server is unavailable*' }
        }
    }
}

Describe 'Adapter selection helpers' {

    It 'does not call Get-NetAdapter with -Physical' {
        # -Physical filters on ConnectorPresent, which a disabled adapter reports
        # as False - hiding the adapter that most needs re-enabling.
        Mock Get-NetAdapter { @() }

        Get-PhysicalNetAdapter | Out-Null

        Should -Invoke Get-NetAdapter -Times 1 -Exactly `
            -ParameterFilter { -not $Physical }
    }

    It 'Get-EthernetAdapter finds real 802.3 adapters including disabled ones' {
        Mock Get-NetAdapter {
            @(
                (New-Adapter -Name 'Real'     -Status 'Up'         -MediaType '802.3'),
                (New-Adapter -Name 'Disabled' -Status 'NotPresent' -MediaType '802.3'),
                (New-Adapter -Name 'Virtual'  -Status 'Up'         -MediaType '802.3' -Virtual $true),
                (New-Adapter -Name 'Software' -Status 'Up'         -MediaType '802.3' -HardwareInterface $false),
                (New-Adapter -Name 'Wireless' -Status 'Up'         -MediaType 'Native 802.11')
            )
        }

        (Get-EthernetAdapter).Name | Should -Be @('Real', 'Disabled')
    }

    It 'Get-WifiAdapter finds real 802.11 adapters including disabled ones' {
        Mock Get-NetAdapter {
            @(
                (New-Adapter -Name 'RealWifi' -Status 'Up'         -MediaType 'Native 802.11'),
                (New-Adapter -Name 'OffWifi'  -Status 'NotPresent' -MediaType 'Native 802.11'),
                (New-Adapter -Name 'VirtWifi' -Status 'Up'         -MediaType 'Native 802.11' -Virtual $true),
                (New-Adapter -Name 'SoftWifi' -Status 'Up'         -MediaType 'Native 802.11' -HardwareInterface $false),
                (New-Adapter -Name 'Wired'    -Status 'Up'         -MediaType '802.3')
            )
        }

        (Get-WifiAdapter).Name | Should -Be @('RealWifi', 'OffWifi')
    }
}

Describe 'Test-AdapterDisabled' {

    It 'treats AdminStatus Down as disabled regardless of Status' -ForEach @(
        @{ Status = 'NotPresent' }
        @{ Status = 'Disabled' }
    ) {
        Test-AdapterDisabled (New-Wifi -Status $Status) | Should -BeTrue
    }

    It 'treats an enabled adapter as not disabled' -ForEach @(
        @{ Status = 'Up' }
        @{ Status = 'Disconnected' }
    ) {
        Test-AdapterDisabled (New-Wifi -Status $Status) | Should -BeFalse
    }

    It 'never matches on the string Disabled in AdminStatus (no such value)' {
        # The original code tested AdminStatus -eq 'Disabled'; that enum only
        # yields Up/Down/Testing, so the branch was unreachable.
        (New-Wifi -Status 'NotPresent').AdminStatus | Should -Not -Be 'Disabled'
        (New-Wifi -Status 'NotPresent').AdminStatus | Should -Be 'Down'
    }
}
