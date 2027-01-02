#Requires -Version 5.1

<#
.SYNOPSIS
    Pester tests for WindowsOptimize.Facts.ps1.

.DESCRIPTION
    Replaces Get-Service and the WSMan drive with fakes. The plugin protects the services
    that WinRM depends on, so a part that can't be read must be an error, never a gap.

.EXAMPLE
    Invoke-Pester -Path .\test\pester\Facts.Tests.ps1

.NOTES
    Author  : Lars Krogh
    Version : 1.1.0
#>


BeforeAll {
    . (Join-Path -Path $PSScriptRoot -ChildPath '..\..\guest\scripts\WindowsOptimize.Facts.ps1')
}

Describe 'Get-WOServiceDependency' {
    BeforeEach {
        $script:winrm = [PSCustomObject]@{ ServiceName = 'WinRM'; ServicesDependedOn = @() }
        $script:rpc = [PSCustomObject]@{ ServiceName = 'RPCSS'; ServicesDependedOn = @() }
        $script:http = [PSCustomObject]@{ ServiceName = 'HTTP'; ServicesDependedOn = @() }
        Mock Get-Service { $winrm }
    }
    It 'lists direct and indirect dependencies once' {
        $winrm.ServicesDependedOn = @($rpc, $http)
        $http.ServicesDependedOn = @($rpc)
        Get-WOServiceDependency -Name 'WinRM' | Should -Be @('HTTP', 'RPCSS')
    }
    It 'ends when services depend on each other' {
        $winrm.ServicesDependedOn = @($rpc)
        $rpc.ServicesDependedOn = @($http)
        $http.ServicesDependedOn = @($rpc)
        Get-WOServiceDependency -Name 'WinRM' | Should -Be @('HTTP', 'RPCSS')
    }
    It 'throws when the dependencies of a service cannot be read' {
        $winrm.ServicesDependedOn = @($rpc)
        $rpc.ServicesDependedOn = $null
        { Get-WOServiceDependency -Name 'WinRM' } | Should -Throw '*dependencies of the service RPCSS*'
    }
}

Describe 'Get-WOSystemFact' {
    It 'reports WinRM as unknown, with the reason, when it cannot be read' {
        Mock Get-WOOperatingSystem { 'os' }
        Mock Get-WOSessionIdentity { 'session' }
        Mock Get-WOPowerConfiguration { 'power' }
        Mock Get-WOWinRMConfiguration { throw 'access denied' }
        $facts = Get-WOSystemFact
        $facts.winrm | Should -BeNullOrEmpty
        $facts.power | Should -Be 'power'
        $facts.errors | Should -Be @('winrm: access denied')
    }
}

Describe 'Get-WOWinRMConfiguration' {
    BeforeEach {
        $script:fakeListener = @{ Transport = 'HTTPS'; Address = '*'; Port = '5986'; Enabled = 'true' }
        $script:fakeAuth = @{ Basic = 'false'; Kerberos = 'true'; Negotiate = 'true'; Certificate = 'false'; CredSSP = 'false' }
        Mock Get-Service { [PSCustomObject]@{ Status = 'Running'; StartType = 'Automatic' } }
        Mock Get-WOServiceDependency { 'HTTP', 'RPCSS' }
        Mock Get-Item { [PSCustomObject]@{ Value = 'false' } }
        Mock Get-ChildItem { [PSCustomObject]@{ Name = 'Listener_1' } } -ParameterFilter { $Path -eq 'WSMan:\localhost\Listener' }
        Mock Get-ChildItem { $fakeListener.GetEnumerator() | ForEach-Object { [PSCustomObject]@{ Name = $_.Key; Value = $_.Value } } } -ParameterFilter { $Path -eq 'WSMan:\localhost\Listener\Listener_1' }
        Mock Get-ChildItem { $fakeAuth.GetEnumerator() | ForEach-Object { [PSCustomObject]@{ Name = $_.Key; Value = $_.Value } } } -ParameterFilter { $Path -eq 'WSMan:\localhost\Service\Auth' }
    }
    It 'returns the service, its dependencies, the listener and the authentication methods' {
        $winrm = Get-WOWinRMConfiguration
        $winrm.service_status | Should -Be 'Running'
        $winrm.service_start | Should -Be 'Automatic'
        $winrm.dependencies | Should -Be @('HTTP', 'RPCSS')
        $winrm.allow_unencrypted | Should -BeFalse
        @($winrm.listeners).Count | Should -Be 1
        $winrm.listeners[0].transport | Should -Be 'HTTPS'
        $winrm.listeners[0].port | Should -Be 5986
        $winrm.listeners[0].enabled | Should -BeTrue
        $winrm.auth.negotiate | Should -BeTrue
        $winrm.auth.basic | Should -BeFalse
    }
    It 'throws when the authentication methods cannot be read' {
        Mock Get-ChildItem { throw 'access denied' } -ParameterFilter { $Path -eq 'WSMan:\localhost\Service\Auth' }
        { Get-WOWinRMConfiguration } | Should -Throw '*access denied*'
    }
}

Describe 'Get-WOSystemFact without power information' {
    It 'reports the power configuration as unknown, with the reason' {
        Mock Get-WOOperatingSystem { 'os' }
        Mock Get-WOSessionIdentity { 'session' }
        Mock Get-WOWinRMConfiguration { 'winrm' }
        Mock Get-WOPowerConfiguration { throw 'error 5' }
        $facts = Get-WOSystemFact
        $facts.power | Should -BeNullOrEmpty
        $facts.winrm | Should -Be 'winrm'
        $facts.errors | Should -Be @('power: error 5')
    }
}
