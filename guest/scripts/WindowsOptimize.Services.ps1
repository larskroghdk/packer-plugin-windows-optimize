#Requires -Version 5.1

<#
.SYNOPSIS
    Reads and sets service start types.

.DESCRIPTION
    Dot-sourced by Invoke-WindowsOptimize.ps1. Reads the start type from the registry, so a
    missing service is reported as absent, and changes it through the service control
    manager with sc.exe, the only inbox tool in Windows PowerShell 5.1 that can set and
    clear delayed automatic start. Services are never started or stopped.

.EXAMPLE
    . .\WindowsOptimize.Services.ps1

.NOTES
    Author  : Lars Krogh
    Version : 1.0.0
#>


function Get-WOServiceStartType {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [Microsoft.Win32.RegistryKey]$Root,
        [Parameter(Mandatory)]
        [ValidatePattern('^[A-Za-z0-9_.\-]+$')]
        [string]$Name
    )
    $path = "SYSTEM\CurrentControlSet\Services\$Name"
    $start = Get-WORegistryValue -Root $Root -Path $path -Name 'Start'
    if (-not $start.present) {
        return [PSCustomObject]@{ present = $false; type = $null; data = $null }
    }
    $delayed = Get-WORegistryValue -Root $Root -Path $path -Name 'DelayedAutostart'
    $startType = switch ($start.data) {
        '0' { 'boot' }
        '1' { 'system' }
        '2' { if ($delayed.present -and $delayed.data -eq '1') { 'automatic_delayed' } else { 'automatic' } }
        '3' { 'manual' }
        '4' { 'disabled' }
        default { "unknown($($start.data))" }
    }
    [PSCustomObject]@{ present = $true; type = $null; data = $startType }
}

function Set-WOServiceStartType {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidatePattern('^[A-Za-z0-9_.\-]+$')]
        [string]$Name,
        [Parameter(Mandatory)]
        [ValidateSet('automatic', 'automatic_delayed', 'manual', 'disabled')]
        [string]$StartType
    )
    $scStart = @{ automatic = 'auto'; automatic_delayed = 'delayed-auto'; manual = 'demand'; disabled = 'disabled' }[$StartType]
    $sc = Join-Path -Path $env:SystemRoot -ChildPath 'System32\sc.exe'
    $result = Invoke-WONativeCommand -FilePath $sc -ArgumentList @('config', $Name, 'start=', $scStart)
    if ($result.ExitCode -ne 0) {
        throw "sc.exe config $Name start= $scStart failed with exit code $($result.ExitCode): $($result.Output)"
    }
}
