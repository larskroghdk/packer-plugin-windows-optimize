#Requires -Version 5.1

<#
.SYNOPSIS
    Pester tests for the service dependency detection in WindowsOptimize.Facts.ps1.

.DESCRIPTION
    Replaces Get-Service with a fake dependency graph. The plugin protects the services in
    the result, so an incomplete list must be an error.

.EXAMPLE
    Invoke-Pester -Path .\test\pester\Facts.Tests.ps1

.NOTES
    Author  : Lars Krogh
    Version : 1.0.0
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
