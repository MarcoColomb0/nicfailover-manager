<#
    Tests for the deployment artifacts. These are pure file assertions - no
    mocking, no elevation, no hardware - and they guard the two things that
    silently break a GPO rollout: task XML that will not parse, and the target
    path drifting apart between NicFailoverTask.xml and Deploy-NicFailover.ps1.
#>

BeforeAll {
    $script:TaskXmlPath   = Join-Path $PSScriptRoot 'NicFailoverTask.xml'
    $script:DeployPath    = Join-Path $PSScriptRoot 'Deploy-NicFailover.ps1'
    $script:ExpectedDir   = 'C:\ProgramData\NicFailover'
}

Describe 'NicFailoverTask.xml' {

    It 'exists' {
        $script:TaskXmlPath | Should -Exist
    }

    It 'parses as XML from the file path (regression: encoding declaration)' {
        # The declaration used to say UTF-16 while the bytes were UTF-8 with no
        # BOM, so any conforming parser threw 'There is no Unicode byte order
        # mark. Cannot switch to Unicode.' and schtasks /Create /XML refused it,
        # meaning the task was never registered on any client.
        $doc = New-Object System.Xml.XmlDocument
        { $doc.Load($script:TaskXmlPath) } | Should -Not -Throw
    }

    It 'loads in MSXML, the parser Task Scheduler actually uses' {
        # This is the check that matters. System.Xml is more forgiving than MSXML,
        # so a file can pass the test above and still be rejected by the Task
        # Scheduler import with SCHED_E_MALFORMEDXML (0x8004131A) /
        # "Switch from current encoding to specified encoding not supported"
        # (0xC00CE56F). Assert against MSXML directly.
        $msxml = New-Object -ComObject MSXML2.DOMDocument.6.0
        $msxml.async = $false
        $loaded = $msxml.load($script:TaskXmlPath)

        $reason = if ($loaded) { '' } else {
            '0x{0:X8}: {1}' -f $msxml.parseError.errorCode, $msxml.parseError.reason.Trim()
        }
        $reason | Should -BeNullOrEmpty
        $loaded | Should -BeTrue
    }

    It 'is UTF-16LE with a BOM, the format Task Scheduler emits and expects' {
        # Guards against a well-meaning re-encode to UTF-8. Note that a UTF-8
        # copy also breaks silently if anything pipes the file through
        # Out-File in Windows PowerShell 5.1, which defaults to UTF-16 and would
        # leave a utf-8 declaration on UTF-16 bytes.
        $bytes = [System.IO.File]::ReadAllBytes($script:TaskXmlPath)

        $bytes.Length | Should -BeGreaterThan 2
        $bytes[0] | Should -Be 0xFF
        $bytes[1] | Should -Be 0xFE
    }

    It 'declares an encoding matching its actual bytes' {
        $bytes = [System.IO.File]::ReadAllBytes($script:TaskXmlPath)
        $hasUtf16Bom = $bytes.Length -ge 2 -and $bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE

        $doc = New-Object System.Xml.XmlDocument
        $doc.Load($script:TaskXmlPath)
        $declared = $doc.FirstChild.Encoding

        if ($hasUtf16Bom) {
            $declared | Should -Match 'utf-16'
        }
        else {
            $declared | Should -Match 'utf-8'
        }
    }

    Context 'contents' {

        BeforeAll {
            $script:Xml = New-Object System.Xml.XmlDocument
            $script:Xml.Load($script:TaskXmlPath)
        }

        It 'runs as SYSTEM with highest privileges' {
            $script:Xml.Task.Principals.Principal.UserId   | Should -Be 'S-1-5-18'
            $script:Xml.Task.Principals.Principal.RunLevel | Should -Be 'HighestAvailable'
        }

        It 'has boot, network-event and periodic triggers' {
            $triggers = $script:Xml.Task.Triggers.ChildNodes | ForEach-Object { $_.LocalName }

            $triggers | Should -Contain 'BootTrigger'
            $triggers | Should -Contain 'EventTrigger'
            $triggers | Should -Contain 'CalendarTrigger'
        }

        It 'polls at the fastest interval Task Scheduler allows' {
            # The polling trigger backstops a dropped NetworkProfile event and is
            # the worst-case time a machine can sit with the wrong adapter state.
            # PT1M is the floor: PT30S is rejected with 0x80041318.
            $script:Xml.Task.Triggers.CalendarTrigger.Repetition.Interval | Should -Be 'PT1M'
        }

        It 'does not let a stuck run suppress more than one poll' {
            # MultipleInstancesPolicy is IgnoreNew, so a hung instance blocks
            # subsequent runs until it is killed. Keep the time limit at or below
            # the poll interval so that window stays bounded.
            $script:Xml.Task.Settings.MultipleInstancesPolicy | Should -Be 'IgnoreNew'
            $script:Xml.Task.Settings.ExecutionTimeLimit      | Should -Be 'PT1M'
        }

        It 'reacts promptly to boot and to network events' {
            $script:Xml.Task.Triggers.BootTrigger.Delay  | Should -Be 'PT10S'
            $script:Xml.Task.Triggers.EventTrigger.Delay | Should -Be 'PT2S'
        }

        It 'omits IdleSettings and MaintenanceSettings (Energy Saver conditions)' {
            # Windows 11 24H2+ Energy Saver defers a task's triggers if it uses
            # IdleSettings or MaintenanceSettings. Removing them satisfies two of
            # the three documented conditions; the third (an interactive logon
            # type) is incompatible with needing SYSTEM to change adapters, so it
            # cannot be met - see the Energy Saver note in the README.
            $script:Xml.Task.Settings.IdleSettings        | Should -BeNullOrEmpty
            $script:Xml.Task.Settings.MaintenanceSettings | Should -BeNullOrEmpty
        }

        It 'is not suppressed by battery conditions' {
            $script:Xml.Task.Settings.DisallowStartIfOnBatteries | Should -Be 'false'
            $script:Xml.Task.Settings.StopIfGoingOnBatteries     | Should -Be 'false'
            $script:Xml.Task.Settings.StartWhenAvailable         | Should -Be 'true'
        }

        It 'is accepted by the Task Scheduler schema itself' {
            # Stronger than an XML well-formedness check: this validates against
            # the real schema, so an out-of-range value (e.g. a sub-minute
            # repetition interval) fails here rather than at deployment.
            $svc = New-Object -ComObject Schedule.Service
            $svc.Connect()
            $definition = $svc.NewTask(0)

            { $definition.XmlText = (Get-Content -Raw $script:TaskXmlPath) } | Should -Not -Throw
        }

        It 'invokes powershell.exe with -NoProfile and a bypassed execution policy' {
            $script:Xml.Task.Actions.Exec.Command   | Should -Be 'powershell.exe'
            $script:Xml.Task.Actions.Exec.Arguments | Should -Match '-NoProfile'
            $script:Xml.Task.Actions.Exec.Arguments | Should -Match '-ExecutionPolicy Bypass'
        }

        It 'invokes the staged copy of the logic script' {
            $expected = Join-Path $script:ExpectedDir 'NicFailover.ps1'
            $script:Xml.Task.Actions.Exec.Arguments | Should -BeLike "*$expected*"
        }
    }
}

Describe 'Deploy-NicFailover.ps1' {

    It 'exists' {
        $script:DeployPath | Should -Exist
    }

    It 'targets the same directory the task XML invokes (drift guard)' {
        # The path is hardcoded in both files with no shared source. If someone
        # changes one and not the other, deployment stages the script to a
        # location the task will never run.
        $deployText = Get-Content -Raw $script:DeployPath
        $deployText | Should -Match ([regex]::Escape("`$TargetDir  = '$script:ExpectedDir'"))

        $doc = New-Object System.Xml.XmlDocument
        $doc.Load($script:TaskXmlPath)
        $doc.Task.Actions.Exec.Arguments | Should -BeLike "*$script:ExpectedDir*"
    }

    It 'registers the task with a cmdlet, not schtasks.exe (regression: swallowed exit code)' {
        # $ErrorActionPreference = 'Stop' does not apply to native executables, so
        # a schtasks failure was discarded by '| Out-Null' and only showed up as a
        # misleading error from Start-ScheduledTask.
        #
        # Tokenize and drop comments before asserting, so the comment above the
        # Register-ScheduledTask call explaining why schtasks was dropped does not
        # itself trip the check.
        $tokens = $null
        [System.Management.Automation.Language.Parser]::ParseFile(
            $script:DeployPath, [ref]$tokens, [ref]$null) | Out-Null

        $code = ($tokens |
            Where-Object { $_.Kind -ne 'Comment' } |
            ForEach-Object { $_.Text }) -join ' '

        $code | Should -Match 'Register-ScheduledTask'
        $code | Should -Not -Match 'schtasks'
    }

    It 'is syntactically valid PowerShell' {
        $errors = $null
        [System.Management.Automation.Language.Parser]::ParseFile(
            $script:DeployPath, [ref]$null, [ref]$errors) | Out-Null

        $errors | Should -BeNullOrEmpty
    }

    It 'exposes an opt-out for the Energy Saver power policy' {
        # Changing machine-wide power policy is intrusive enough to need an
        # escape hatch that does not require editing the script.
        $deployText = Get-Content -Raw $script:DeployPath
        $deployText | Should -Match '\$SkipEnergySaverPolicy'
    }

    It 'probes for the Energy Saver setting before writing it' {
        # The setting name could not be verified on the dev machine (no battery),
        # so the code must confirm ESBATTTHRESHOLD exists rather than blindly
        # setting an unknown power key.
        $deployText = Get-Content -Raw $script:DeployPath
        $deployText | Should -Match 'ESBATTTHRESHOLD'
        $deployText | Should -Match 'notmatch\s+.ESBATTTHRESHOLD'
    }
}

Describe 'NicFailover.ps1' {

    It 'is syntactically valid PowerShell' {
        $errors = $null
        [System.Management.Automation.Language.Parser]::ParseFile(
            (Join-Path $PSScriptRoot 'NicFailover.ps1'), [ref]$null, [ref]$errors) | Out-Null

        $errors | Should -BeNullOrEmpty
    }

    It 'can be dot-sourced without executing (test harness depends on this)' {
        Mock Get-NetAdapter { throw 'Get-NetAdapter must not be called at load time' }

        { . (Join-Path $PSScriptRoot 'NicFailover.ps1') } | Should -Not -Throw
        Should -Invoke Get-NetAdapter -Times 0 -Exactly
    }
}
