#Requires -Version 5.1

<#
.SYNOPSIS
    Pester tests for the Apply action of Invoke-WindowsOptimize.ps1.

.DESCRIPTION
    Loads the functions of the entry script without running an action and mocks everything
    that writes, so that the dispatch and the error handling can be tested without changing
    the machine.

.EXAMPLE
    Invoke-Pester -Path .\test\pester\Apply.Tests.ps1

.NOTES
    Author  : Lars Krogh
    Version : 1.0.0
#>


BeforeAll {
    $scripts = Join-Path -Path $PSScriptRoot -ChildPath '..\..\guest\scripts'
    foreach ($part in 'NativeCommand', 'Registry', 'Services', 'ScheduledTasks', 'Power') {
        . (Join-Path -Path $scripts -ChildPath "WindowsOptimize.$part.ps1")
    }
    $entry = (Resolve-Path -Path (Join-Path -Path $scripts -ChildPath 'Invoke-WindowsOptimize.ps1')).Path
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($entry, [ref]$null, [ref]$null)
    $functions = $ast.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)
    . ([scriptblock]::Create(($functions.Extent.Text -join "`n")))

    function New-ApplyItem {
        param([string]$Id, [hashtable]$Target, [hashtable]$Want)
        [PSCustomObject]@{ id = $Id; target = [PSCustomObject]$Target; want = [PSCustomObject]$Want }
    }
}

Describe 'Invoke-WOApply' {
    BeforeEach {
        $script:active = '381b4222-f694-41f0-9685-ff5bb260df2e'
        $script:other = '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c'
        $script:sleep = '238c9fa8-0aad-41ed-83f4-97be242c8f20'
        $script:standby = '29f6c1db-86da-48c5-9fdb-f2b67b1f44da'
        Mock Write-WOLog {}
        Mock Set-WORegistryValue {}
        Mock Remove-WORegistryValue {}
        Mock Set-WOServiceStartType {}
        Mock Set-WOScheduledTaskState {}
        Mock Set-WOPowerSettingIndex {}
        Mock Set-WOActivePowerScheme {}
        Mock Set-WOHibernation {}
        Mock Get-WOActivePowerScheme { $active }
    }
    It 'passes each kind of target to its writer' {
        $results = Invoke-WOApply -Items @(
            New-ApplyItem -Id 'registry' -Target @{ kind = 'registry'; path = 'SOFTWARE\Example'; name = 'Value' } -Want @{ present = $true; type = 'REG_DWORD'; data = '1' }
            New-ApplyItem -Id 'absent' -Target @{ kind = 'registry'; path = 'SOFTWARE\Example'; name = 'Gone' } -Want @{ present = $false; type = ''; data = '' }
            New-ApplyItem -Id 'service' -Target @{ kind = 'service'; name = 'Example' } -Want @{ present = $true; data = 'disabled' }
            New-ApplyItem -Id 'task' -Target @{ kind = 'scheduled_task'; path = '\Example\'; name = 'Task' } -Want @{ present = $true; data = 'disabled' }
            New-ApplyItem -Id 'setting' -Target @{ kind = 'power_setting'; scheme = $other; subgroup = $sleep; setting = $standby; power_source = 'ac' } -Want @{ present = $true; data = '4294967295' }
            New-ApplyItem -Id 'scheme' -Target @{ kind = 'power_scheme' } -Want @{ present = $true; data = $other }
            New-ApplyItem -Id 'hibernation' -Target @{ kind = 'hibernation' } -Want @{ present = $true; data = 'disabled' }
        )
        $results.id | Should -Be @('registry', 'absent', 'service', 'task', 'setting', 'scheme', 'hibernation')
        $results.ok | Should -Not -Contain $false
        Should -Invoke Set-WORegistryValue -Times 1 -Exactly -ParameterFilter { $Path -eq 'SOFTWARE\Example' -and $Name -eq 'Value' -and $Type -eq 'REG_DWORD' -and $Data -eq '1' }
        Should -Invoke Remove-WORegistryValue -Times 1 -Exactly -ParameterFilter { $Path -eq 'SOFTWARE\Example' -and $Name -eq 'Gone' }
        Should -Invoke Set-WOServiceStartType -Times 1 -Exactly -ParameterFilter { $Name -eq 'Example' -and $StartType -eq 'disabled' }
        Should -Invoke Set-WOScheduledTaskState -Times 1 -Exactly -ParameterFilter { $TaskPath -eq '\Example\' -and $TaskName -eq 'Task' -and $State -eq 'disabled' }
        Should -Invoke Set-WOPowerSettingIndex -Times 1 -Exactly -ParameterFilter { $Scheme -eq $other -and $PowerSource -eq 'ac' -and $Index -eq [uint32]::MaxValue }
        Should -Invoke Set-WOActivePowerScheme -Times 1 -Exactly -ParameterFilter { $Scheme -eq $other }
        Should -Invoke Set-WOHibernation -Times 1 -Exactly -ParameterFilter { $State -eq 'disabled' }
    }
    It 'reports a failed target and continues with the next' {
        Mock Set-WOServiceStartType { throw 'access denied' } -ParameterFilter { $Name -eq 'First' }
        $results = Invoke-WOApply -Items @(
            New-ApplyItem -Id 'first' -Target @{ kind = 'service'; name = 'First' } -Want @{ present = $true; data = 'disabled' }
            New-ApplyItem -Id 'unknown' -Target @{ kind = 'firewall' } -Want @{ present = $true; data = 'off' }
            New-ApplyItem -Id 'last' -Target @{ kind = 'service'; name = 'Last' } -Want @{ present = $true; data = 'disabled' }
        )
        $results.ok | Should -Be @($false, $false, $true)
        $results[0].error | Should -Be 'access denied'
        $results[1].error | Should -BeLike '*firewall*'
        $results[2].error | Should -BeNullOrEmpty
    }
    It 'activates the active scheme again, once, after its settings were written' {
        $null = Invoke-WOApply -Items @(
            New-ApplyItem -Id 'ac' -Target @{ kind = 'power_setting'; scheme = $active; subgroup = $sleep; setting = $standby; power_source = 'ac' } -Want @{ present = $true; data = '0' }
            New-ApplyItem -Id 'dc' -Target @{ kind = 'power_setting'; scheme = $active; subgroup = $sleep; setting = $standby; power_source = 'dc' } -Want @{ present = $true; data = '0' }
        )
        Should -Invoke Set-WOActivePowerScheme -Times 1 -Exactly -ParameterFilter { $Scheme -eq $active }
    }
    It 'does not activate a scheme when only an inactive one was written' {
        $null = Invoke-WOApply -Items @(
            New-ApplyItem -Id 'ac' -Target @{ kind = 'power_setting'; scheme = $other; subgroup = $sleep; setting = $standby; power_source = 'ac' } -Want @{ present = $true; data = '0' }
        )
        Should -Invoke Set-WOActivePowerScheme -Times 0 -Exactly
    }
    It 'fails the power settings, and nothing else, when the scheme cannot be reactivated' {
        Mock Set-WOActivePowerScheme { throw 'error 5' }
        $results = Invoke-WOApply -Items @(
            New-ApplyItem -Id 'ac' -Target @{ kind = 'power_setting'; scheme = $active; subgroup = $sleep; setting = $standby; power_source = 'ac' } -Want @{ present = $true; data = '0' }
            New-ApplyItem -Id 'service' -Target @{ kind = 'service'; name = 'Example' } -Want @{ present = $true; data = 'disabled' }
        )
        $results.ok | Should -Be @($false, $true)
        $results[0].error | Should -BeLike '*could not be reactivated: error 5'
    }
}
