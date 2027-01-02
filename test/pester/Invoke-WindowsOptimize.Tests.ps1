#Requires -Version 5.1

<#
.SYNOPSIS
    Pester tests for the Invoke-WindowsOptimize.ps1 entry point.

.DESCRIPTION
    Runs the read-only actions and WriteJournal in a child process, as the plugin does, and
    checks the JSON contract, the exit codes and the UTF-8 encoding without a byte order
    mark. WriteJournal runs with ProgramData redirected to the test drive. Apply runs only
    with requests that change nothing: a value that is already absent, and wanted values that
    are rejected before anything is written.

.EXAMPLE
    Invoke-Pester -Path .\test\pester\Invoke-WindowsOptimize.Tests.ps1

.NOTES
    Author  : Lars Krogh
    Version : 1.4.0
#>


Describe 'Invoke-WindowsOptimize.ps1' {
    BeforeAll {
        $script:entry = Join-Path -Path $PSScriptRoot -ChildPath '..\..\guest\scripts\Invoke-WindowsOptimize.ps1'
        $script:shell = (Get-Process -Id $PID).Path
        function Invoke-Entry {
            <#
            .SYNOPSIS
                Runs Invoke-WindowsOptimize.ps1 in a child process, as the plugin does.

            .DESCRIPTION
                Writes the input as JSON to the test drive and runs the entry script with -File
                in the same PowerShell edition as the test. Returns the exit code, the stderr
                text and the raw bytes of the output file.

            .PARAMETER Action
                The guest action to run.

            .PARAMETER InputJson
                The request as JSON text. When omitted, no -InputPath is passed.

            .OUTPUTS
                System.Management.Automation.PSCustomObject with ExitCode, StdErr and Bytes.
            #>
            param (
                [string]$Action,
                [string]$InputJson
            )
            $outputPath = Join-Path -Path $TestDrive -ChildPath "$Action-output.json"
            $errorPath = Join-Path -Path $TestDrive -ChildPath "$Action-stderr.txt"
            Remove-Item -LiteralPath $outputPath -ErrorAction SilentlyContinue
            $arguments = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', "`"$entry`"", '-Action', $Action, '-OutputPath', "`"$outputPath`"")
            if ($PSBoundParameters.ContainsKey('InputJson')) {
                $inputPath = Join-Path -Path $TestDrive -ChildPath "$Action-input.json"
                [IO.File]::WriteAllText($inputPath, $InputJson, (New-Object System.Text.UTF8Encoding ($false)))
                $arguments += @('-InputPath', "`"$inputPath`"")
            }
            $process = Start-Process -FilePath $shell -ArgumentList $arguments -Wait -PassThru -NoNewWindow -RedirectStandardError $errorPath -RedirectStandardOutput (Join-Path -Path $TestDrive -ChildPath "$Action-stdout.txt")
            [PSCustomObject]@{
                ExitCode = $process.ExitCode
                StdErr   = [IO.File]::ReadAllText($errorPath)
                Bytes    = if (Test-Path -LiteralPath $outputPath) { [IO.File]::ReadAllBytes($outputPath) } else { $null }
            }
        }
        function ConvertFrom-EntryOutput {
            <#
            .SYNOPSIS
                Decodes the output bytes of an action.

            .DESCRIPTION
                Fails the test when the bytes start with a UTF-8 byte order mark, which the Go
                decoder does not expect, and returns the parsed JSON otherwise.

            .PARAMETER Bytes
                The raw output file contents.

            .OUTPUTS
                System.Management.Automation.PSCustomObject
            #>
            param (
                [byte[]]$Bytes
            )
            $Bytes | Should -Not -BeNullOrEmpty
            ($Bytes.Length -ge 3 -and $Bytes[0] -eq 0xEF -and $Bytes[1] -eq 0xBB -and $Bytes[2] -eq 0xBF) | Should -BeFalse
            [Text.Encoding]::UTF8.GetString($Bytes) | ConvertFrom-Json
        }
    }

    It 'Detect returns the facts the plugin decodes' {
        $result = Invoke-Entry -Action 'Detect'
        $result.ExitCode | Should -Be 0
        $facts = ConvertFrom-EntryOutput -Bytes $result.Bytes
        $facts.os.major | Should -Be 10
        $facts.os.build | Should -BeGreaterThan 14000
        $facts.os.product_type | Should -BeIn 1, 2, 3
        $facts.os.is_64bit_process | Should -BeTrue
        $facts.session.user_name | Should -Not -BeNullOrEmpty
        $facts.power.active_scheme | Should -Match '^[0-9a-f-]{36}$'
        @($facts.power.schemes) | Should -Contain $facts.power.active_scheme
        $facts.PSObject.Properties.Name | Should -Contain 'winrm'
        , $facts.errors | Should -BeOfType [object[]]
    }
    It 'Detect and Probe return the same boot time' {
        $detected = ConvertFrom-EntryOutput -Bytes (Invoke-Entry -Action 'Detect').Bytes
        $probed = ConvertFrom-EntryOutput -Bytes (Invoke-Entry -Action 'Probe').Bytes
        $detected.os.boot_time | Should -Not -BeNullOrEmpty
        $detected.os.boot_time | Should -Be $probed.boot_time
    }
    It 'Apply returns one result per target and exits 0 when targets fail' {
        $request = ConvertTo-Json -Depth 4 -InputObject @(
            @{ id = 'absent'; target = @{ kind = 'registry'; path = 'SOFTWARE\packer-plugin-windows-optimize-missing'; name = 'Value' }; want = @{ present = $false; type = ''; data = '' } }
            @{ id = 'registry'; target = @{ kind = 'registry'; path = 'SOFTWARE\packer-plugin-windows-optimize-missing'; name = 'Value' }; want = @{ present = $true; type = 'REG_DWORD'; data = 'text' } }
            @{ id = 'service'; target = @{ kind = 'service'; name = 'packer-plugin-windows-optimize-missing' }; want = @{ present = $true; type = ''; data = 'invalid' } }
            @{ id = 'setting'; target = @{ kind = 'power_setting'; scheme = 'x'; subgroup = 'x'; setting = 'x'; power_source = 'ac' }; want = @{ present = $true; type = ''; data = 'text' } }
            @{ id = 'hibernation'; target = @{ kind = 'hibernation' }; want = @{ present = $true; type = ''; data = 'invalid' } }
        )
        $result = Invoke-Entry -Action 'Apply' -InputJson $request
        $result.ExitCode | Should -Be 0
        $items = @((ConvertFrom-EntryOutput -Bytes $result.Bytes).items)
        $items.id | Should -Be @('absent', 'registry', 'service', 'setting', 'hibernation')
        $items.ok | Should -Be @($true, $false, $false, $false, $false)
        $items[1].error | Should -Not -BeNullOrEmpty
        Test-Path -Path 'HKLM:\SOFTWARE\packer-plugin-windows-optimize-missing' | Should -BeFalse
    }
    It 'Probe returns a boot time' {
        $result = Invoke-Entry -Action 'Probe'
        $result.ExitCode | Should -Be 0
        $probe = ConvertFrom-EntryOutput -Bytes $result.Bytes
        [datetime]::Parse($probe.boot_time) | Should -BeLessThan (Get-Date).AddMinutes(1)
    }
    It 'Inspect returns one item per request in order, with per-item errors' {
        $request = @'
[{"id":"a","target":{"kind":"service","path":"","name":"PlugPlay","scheme":"","subgroup":"","setting":"","power_source":""}},
 {"id":"b","target":{"kind":"service","path":"","name":"NoSuchServicePester","scheme":"","subgroup":"","setting":"","power_source":""}},
 {"id":"c","target":{"kind":"unknown","path":"","name":"","scheme":"","subgroup":"","setting":"","power_source":""}},
 {"id":"d","target":{"kind":"power_scheme","path":"","name":"","scheme":"","subgroup":"","setting":"","power_source":""}}]
'@
        $result = Invoke-Entry -Action 'Inspect' -InputJson $request
        $result.ExitCode | Should -Be 0
        $items = @((ConvertFrom-EntryOutput -Bytes $result.Bytes).items)
        $items.id | Should -Be @('a', 'b', 'c', 'd')
        $items[0].present | Should -BeTrue
        $items[0].data | Should -BeIn 'automatic', 'manual'
        $items[1].present | Should -BeFalse
        $items[1].error | Should -BeNullOrEmpty
        $items[2].error | Should -Match 'Unsupported target kind'
        $items[3].data | Should -Match '^[0-9a-f-]{36}$'
    }
    It 'Inspect keeps a single item as a JSON array' {
        $request = '[{"id":"only","target":{"kind":"hibernation","path":"","name":"","scheme":"","subgroup":"","setting":"","power_source":""}}]'
        $result = Invoke-Entry -Action 'Inspect' -InputJson $request
        [Text.Encoding]::UTF8.GetString($result.Bytes) | Should -Match '^\{"items":\['
    }
    It 'ReadJournal returns the journal path under ProgramData' {
        $result = Invoke-Entry -Action 'ReadJournal'
        $result.ExitCode | Should -Be 0
        $journal = ConvertFrom-EntryOutput -Bytes $result.Bytes
        $journal.path | Should -Be (Join-Path -Path $env:ProgramData -ChildPath 'packer-plugin-windows-optimize\journal.json')
        $journal.PSObject.Properties.Name | Should -Contain 'content'
    }
    It 'ReadJournal refuses a journal directory that is a link' {
        $programData = Join-Path -Path $TestDrive -ChildPath 'ProgramData'
        $target = Join-Path -Path $programData -ChildPath 'elsewhere'
        $link = Join-Path -Path $programData -ChildPath 'packer-plugin-windows-optimize'
        $null = New-Item -ItemType Directory -Path $target
        $null = New-Item -ItemType Junction -Path $link -Target $target
        $saved = $env:ProgramData
        try {
            $env:ProgramData = $programData
            $result = Invoke-Entry -Action 'ReadJournal'
        }
        finally {
            $env:ProgramData = $saved
            [IO.Directory]::Delete($link)
        }
        $result.ExitCode | Should -Be 1
        $result.StdErr | Should -Match 'not a plain directory'
        $result.Bytes | Should -BeNullOrEmpty
    }
    Context 'WriteJournal' {
        BeforeAll {
            $script:elevated = ([System.Security.Principal.WindowsPrincipal][System.Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
        }
        BeforeEach {
            $script:savedProgramData = $env:ProgramData
            $env:ProgramData = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
            $script:directory = Join-Path -Path $env:ProgramData -ChildPath 'packer-plugin-windows-optimize'
            $script:journal = Join-Path -Path $directory -ChildPath 'journal.json'
            $null = New-Item -ItemType Directory -Path $env:ProgramData
        }
        AfterEach {
            $env:ProgramData = $savedProgramData
        }
        It 'replaces the journal, admits only SYSTEM and Administrators, and deletes it' {
            if (-not $elevated) {
                Set-ItResult -Skipped -Because 'giving the directory to Administrators needs an elevated session'
            }
            $source = Join-Path -Path $TestDrive -ChildPath 'uploaded.json'
            foreach ($content in '{"schema_version":1}', '{"schema_version":1,"entries":[]}') {
                [IO.File]::WriteAllText($source, $content)
                (Invoke-Entry -Action 'WriteJournal' -InputJson (@{ source = $source } | ConvertTo-Json)).ExitCode | Should -Be 0
                [IO.File]::ReadAllText($journal) | Should -Be $content
            }
            $acl = Get-Acl -LiteralPath $directory
            $acl.AreAccessRulesProtected | Should -BeTrue
            $acl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value | Should -Be 'S-1-5-32-544'
            $sids = $acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]).IdentityReference.Value | Sort-Object
            $sids | Should -Be @('S-1-5-18', 'S-1-5-32-544')
            (Invoke-Entry -Action 'WriteJournal' -InputJson '{"source":""}').ExitCode | Should -Be 0
            Test-Path -LiteralPath $journal | Should -BeFalse
        }
        It 'succeeds when there is no journal to delete' {
            (Invoke-Entry -Action 'WriteJournal' -InputJson '{"source":""}').ExitCode | Should -Be 0
        }
        It 'neither writes nor deletes through a journal directory that is a link' {
            $target = Join-Path -Path $env:ProgramData -ChildPath 'elsewhere'
            $kept = Join-Path -Path $target -ChildPath 'journal.json'
            $null = New-Item -ItemType Directory -Path $target
            [IO.File]::WriteAllText($kept, 'keep')
            $null = New-Item -ItemType Junction -Path $directory -Target $target
            try {
                $results = foreach ($request in '{"source":""}', (@{ source = $kept } | ConvertTo-Json)) {
                    Invoke-Entry -Action 'WriteJournal' -InputJson $request
                }
            }
            finally {
                [IO.Directory]::Delete($directory)
            }
            $results.ExitCode | Should -Be @(1, 1)
            $results.StdErr | Should -Match 'not a plain directory'
            [IO.File]::ReadAllText($kept) | Should -Be 'keep'
        }
    }
    It 'exits 1 with the error on stderr when a required input is missing' {
        $result = Invoke-Entry -Action 'Inspect'
        $result.ExitCode | Should -Be 1
        $result.StdErr | Should -Match 'requires -InputPath'
        $result.Bytes | Should -BeNullOrEmpty
    }
}
