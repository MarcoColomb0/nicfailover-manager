<#
    Unit tests for the NicFailover decision logic.

    NicFailover.ps1 is dot-sourced, which defines its functions without running
    anything (see the InvocationName guard at the bottom of that file).
    Get-NetAdapter is mocked with fixture objects, so the real adapter-selection
    filters are exercised for the cases that matter but no hardware is touched.

    Requires Pester 5:
        Install-Module Pester -MinimumVersion 5.5 -Scope CurrentUser -Force -SkipPublisherCheck
        Invoke-Pester
#>

BeforeAll {
    . (Join-Path $PSScriptRoot 'NicFailover.ps1')

    function New-Adapter {
        param(
            [string]$Name,
            [string]$Status,
            [string]$MediaType = '802.3',
            [bool]$Virtual = $false
        )
        [pscustomobject]@{
            Name              = $Name
            Status            = $Status
            PhysicalMediaType = $MediaType
            # Mirrors real Get-NetAdapter behaviour: AdminStatus is the IF-MIB
            # ifAdminStatus enum (Up/Down/Testing) and never says 'Disabled'.
            AdminStatus       = if ($Status -eq 'Disabled') { 'Down' } else { 'Up' }
            Virtual           = $Virtual
        }
    }

    function New-Ethernet { param([string]$Status, [string]$Name = 'Ethernet')
        New-Adapter -Name $Name -Status $Status -MediaType '802.3' }

    function New-Wifi { param([string]$Status, [string]$Name = 'Wi-Fi')
        New-Adapter -Name $Name -Status $Status -MediaType 'Native 802.11' }
}

Describe 'Invoke-NicFailover' {

    BeforeEach {
        # Keep the filesystem and the real NetAdapter cmdlets out of it.
        Mock Write-Log {}
        Mock Initialize-NicFailoverLog {}
        Mock Enable-NetAdapter {}
        Mock Disable-NetAdapter {}
    }

    Context 'Ethernet has link' {

        It 'disables Wi-Fi' {
            Mock Get-NetAdapter { @((New-Ethernet -Status 'Up'), (New-Wifi -Status 'Up')) }

            Invoke-NicFailover

            Should -Invoke Disable-NetAdapter -Times 1 -Exactly `
                -ParameterFilter { $Name -eq 'Wi-Fi' }
        }

        It 'does not re-disable Wi-Fi that is already disabled (idempotent)' {
            Mock Get-NetAdapter { @((New-Ethernet -Status 'Up'), (New-Wifi -Status 'Disabled')) }

            Invoke-NicFailover

            Should -Invoke Disable-NetAdapter -Times 0 -Exactly
            Should -Invoke Enable-NetAdapter  -Times 0 -Exactly
        }
    }

    Context 'Ethernet has no link' {

        It 'enables a disabled Wi-Fi adapter' {
            Mock Get-NetAdapter { @((New-Ethernet -Status 'Disconnected'), (New-Wifi -Status 'Disabled')) }

            Invoke-NicFailover

            Should -Invoke Enable-NetAdapter -Times 1 -Exactly `
                -ParameterFilter { $Name -eq 'Wi-Fi' }
        }

        It 'leaves an already-enabled Wi-Fi adapter alone' {
            Mock Get-NetAdapter { @((New-Ethernet -Status 'Disconnected'), (New-Wifi -Status 'Up')) }

            Invoke-NicFailover

            Should -Invoke Enable-NetAdapter  -Times 0 -Exactly
            Should -Invoke Disable-NetAdapter -Times 0 -Exactly
        }
    }

    Context 'no Ethernet adapter present (regression: undock strands Wi-Fi)' {

        It 'enables Wi-Fi when the Ethernet adapter has vanished entirely' {
            # A dock / USB NIC disappears on undock. The original code returned
            # early here and left Wi-Fi disabled, i.e. no connectivity at all.
            Mock Get-NetAdapter { @(New-Wifi -Status 'Disabled') }

            Invoke-NicFailover

            Should -Invoke Enable-NetAdapter -Times 1 -Exactly `
                -ParameterFilter { $Name -eq 'Wi-Fi' }
        }

        It 'enables Wi-Fi when the only Ethernet adapter reports NotPresent' {
            Mock Get-NetAdapter { @((New-Ethernet -Status 'NotPresent'), (New-Wifi -Status 'Disabled')) }

            Invoke-NicFailover

            Should -Invoke Enable-NetAdapter -Times 1 -Exactly `
                -ParameterFilter { $Name -eq 'Wi-Fi' }
        }
    }

    Context 'virtual adapter filtering' {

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

    Context 'no Wi-Fi adapter present' {

        It 'does nothing at all' {
            Mock Get-NetAdapter { @(New-Ethernet -Status 'Up') }

            Invoke-NicFailover

            Should -Invoke Enable-NetAdapter  -Times 0 -Exactly
            Should -Invoke Disable-NetAdapter -Times 0 -Exactly
        }
    }

    Context 'disabled Ethernet is re-enabled to keep link detection working' {

        It 'enables an Ethernet adapter found disabled' {
            Mock Get-NetAdapter { @((New-Ethernet -Status 'Disabled'), (New-Wifi -Status 'Up')) }

            Invoke-NicFailover

            Should -Invoke Enable-NetAdapter -Times 1 -Exactly `
                -ParameterFilter { $Name -eq 'Ethernet' }
        }

        It 'leaves disabled Ethernet alone when -DisableEthernetWhenDown is set' {
            Mock Get-NetAdapter { @((New-Ethernet -Status 'Disabled'), (New-Wifi -Status 'Up')) }

            Invoke-NicFailover -DisableEthernetWhenDown

            Should -Invoke Enable-NetAdapter -Times 0 -Exactly `
                -ParameterFilter { $Name -eq 'Ethernet' }
        }
    }

    Context '-DisableEthernetWhenDown (regression: AdminStatus never equals Disabled)' {

        It 'disables an Ethernet adapter that has no link' {
            Mock Get-NetAdapter { @((New-Ethernet -Status 'Disconnected'), (New-Wifi -Status 'Up')) }

            Invoke-NicFailover -DisableEthernetWhenDown

            Should -Invoke Disable-NetAdapter -Times 1 -Exactly `
                -ParameterFilter { $Name -eq 'Ethernet' }
        }

        It 'does not re-disable Ethernet that is already disabled' {
            # The original test was 'AdminStatus -ne Disabled', which is always
            # true, so every 5-minute poll re-issued Disable-NetAdapter and wrote
            # a duplicate log line forever.
            Mock Get-NetAdapter { @((New-Ethernet -Status 'Disabled'), (New-Wifi -Status 'Up')) }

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
                -ParameterFilter { $Message -like 'ERROR: *RPC server is unavailable*' }
        }
    }
}

Describe 'Adapter selection helpers' {

    It 'Get-EthernetAdapter picks only real, present 802.3 adapters' {
        Mock Get-NetAdapter {
            @(
                (New-Adapter -Name 'Real'      -Status 'Up'         -MediaType '802.3'),
                (New-Adapter -Name 'Virtual'   -Status 'Up'         -MediaType '802.3'        -Virtual $true),
                (New-Adapter -Name 'Absent'    -Status 'NotPresent' -MediaType '802.3'),
                (New-Adapter -Name 'Wireless'  -Status 'Up'         -MediaType 'Native 802.11')
            )
        }

        (Get-EthernetAdapter).Name | Should -Be 'Real'
    }

    It 'Get-WifiAdapter picks only real, present 802.11 adapters' {
        Mock Get-NetAdapter {
            @(
                (New-Adapter -Name 'RealWifi' -Status 'Up'         -MediaType 'Native 802.11'),
                (New-Adapter -Name 'VirtWifi' -Status 'Up'         -MediaType 'Native 802.11' -Virtual $true),
                (New-Adapter -Name 'GoneWifi' -Status 'NotPresent' -MediaType 'Native 802.11'),
                (New-Adapter -Name 'Wired'    -Status 'Up'         -MediaType '802.3')
            )
        }

        (Get-WifiAdapter).Name | Should -Be 'RealWifi'
    }
}
