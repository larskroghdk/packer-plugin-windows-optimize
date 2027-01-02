#Requires -Version 5.1

<#
.SYNOPSIS
    Reads and sets power schemes, power setting indexes and hibernation.

.DESCRIPTION
    Dot-sourced by Invoke-WindowsOptimize.ps1. Power schemes and setting indexes are read
    and written through the documented powrprof.dll API, because powercfg.exe output is
    localized. Hibernation is read from the registry and switched with powercfg.exe
    /hibernate, which also creates or deletes hiberfil.sys.

.EXAMPLE
    . .\WindowsOptimize.Power.ps1

.NOTES
    Author  : Lars Krogh
    Version : 1.0.0
#>


function Initialize-WOPowerApi {
    [CmdletBinding()]
    param()
    if ($null -ne ('WindowsOptimize.PowerApi' -as [type])) {
        return
    }
    Add-Type -Namespace 'WindowsOptimize' -Name 'PowerApi' -MemberDefinition @'
[DllImport("powrprof.dll")]
public static extern uint PowerEnumerate(IntPtr RootPowerKey, IntPtr SchemeGuid, IntPtr SubGroupOfPowerSettingsGuid, uint AccessFlags, uint Index, byte[] Buffer, ref uint BufferSize);
[DllImport("powrprof.dll")]
public static extern uint PowerGetActiveScheme(IntPtr UserRootPowerKey, out IntPtr ActivePolicyGuid);
[DllImport("powrprof.dll")]
public static extern uint PowerSetActiveScheme(IntPtr UserRootPowerKey, ref Guid SchemeGuid);
[DllImport("powrprof.dll")]
public static extern uint PowerReadACValueIndex(IntPtr RootPowerKey, ref Guid SchemeGuid, ref Guid SubGroupOfPowerSettingsGuid, ref Guid PowerSettingGuid, out uint AcValueIndex);
[DllImport("powrprof.dll")]
public static extern uint PowerReadDCValueIndex(IntPtr RootPowerKey, ref Guid SchemeGuid, ref Guid SubGroupOfPowerSettingsGuid, ref Guid PowerSettingGuid, out uint DcValueIndex);
[DllImport("powrprof.dll")]
public static extern uint PowerWriteACValueIndex(IntPtr RootPowerKey, ref Guid SchemeGuid, ref Guid SubGroupOfPowerSettingsGuid, ref Guid PowerSettingGuid, uint AcValueIndex);
[DllImport("powrprof.dll")]
public static extern uint PowerWriteDCValueIndex(IntPtr RootPowerKey, ref Guid SchemeGuid, ref Guid SubGroupOfPowerSettingsGuid, ref Guid PowerSettingGuid, uint DcValueIndex);
[DllImport("kernel32.dll")]
public static extern IntPtr LocalFree(IntPtr hMem);
'@
}

function Get-WOPowerSchemeList {
    [CmdletBinding()]
    [OutputType([string[]])]
    param()
    Initialize-WOPowerApi
    $accessScheme = 16
    $errorNoMoreItems = 259
    $index = 0
    while ($true) {
        $buffer = New-Object byte[] 16
        $size = [uint32]16
        $code = [WindowsOptimize.PowerApi]::PowerEnumerate([IntPtr]::Zero, [IntPtr]::Zero, [IntPtr]::Zero, $accessScheme, $index, $buffer, [ref]$size)
        if ($code -eq $errorNoMoreItems) {
            break
        }
        if ($code -ne 0) {
            throw "PowerEnumerate failed with error $code"
        }
        (New-Object Guid (, $buffer)).ToString()
        $index++
    }
}

function Get-WOActivePowerScheme {
    [CmdletBinding()]
    [OutputType([string])]
    param()
    Initialize-WOPowerApi
    $pointer = [IntPtr]::Zero
    $code = [WindowsOptimize.PowerApi]::PowerGetActiveScheme([IntPtr]::Zero, [ref]$pointer)
    if ($code -ne 0) {
        throw "PowerGetActiveScheme failed with error $code"
    }
    try {
        ([Runtime.InteropServices.Marshal]::PtrToStructure($pointer, [type][Guid])).ToString()
    }
    finally {
        $null = [WindowsOptimize.PowerApi]::LocalFree($pointer)
    }
}

function Set-WOActivePowerScheme {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [guid]$Scheme
    )
    Initialize-WOPowerApi
    $code = [WindowsOptimize.PowerApi]::PowerSetActiveScheme([IntPtr]::Zero, [ref]$Scheme)
    if ($code -ne 0) {
        throw "PowerSetActiveScheme $Scheme failed with error $code"
    }
}

function Get-WOPowerSettingIndex {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [guid]$Scheme,
        [Parameter(Mandatory)]
        [guid]$Subgroup,
        [Parameter(Mandatory)]
        [guid]$Setting,
        [Parameter(Mandatory)]
        [ValidateSet('ac', 'dc')]
        [string]$PowerSource
    )
    Initialize-WOPowerApi
    $index = [uint32]0
    if ($PowerSource -eq 'ac') {
        $code = [WindowsOptimize.PowerApi]::PowerReadACValueIndex([IntPtr]::Zero, [ref]$Scheme, [ref]$Subgroup, [ref]$Setting, [ref]$index)
    }
    else {
        $code = [WindowsOptimize.PowerApi]::PowerReadDCValueIndex([IntPtr]::Zero, [ref]$Scheme, [ref]$Subgroup, [ref]$Setting, [ref]$index)
    }
    if ($code -eq 2) {
        return [PSCustomObject]@{ present = $false; type = $null; data = $null }
    }
    if ($code -ne 0) {
        throw "PowerRead$($PowerSource.ToUpperInvariant())ValueIndex failed with error $code"
    }
    [PSCustomObject]@{ present = $true; type = $null; data = [string]$index }
}

function Set-WOPowerSettingIndex {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [guid]$Scheme,
        [Parameter(Mandatory)]
        [guid]$Subgroup,
        [Parameter(Mandatory)]
        [guid]$Setting,
        [Parameter(Mandatory)]
        [ValidateSet('ac', 'dc')]
        [string]$PowerSource,
        [Parameter(Mandatory)]
        [uint32]$Index
    )
    Initialize-WOPowerApi
    if ($PowerSource -eq 'ac') {
        $code = [WindowsOptimize.PowerApi]::PowerWriteACValueIndex([IntPtr]::Zero, [ref]$Scheme, [ref]$Subgroup, [ref]$Setting, $Index)
    }
    else {
        $code = [WindowsOptimize.PowerApi]::PowerWriteDCValueIndex([IntPtr]::Zero, [ref]$Scheme, [ref]$Subgroup, [ref]$Setting, $Index)
    }
    if ($code -ne 0) {
        throw "PowerWrite$($PowerSource.ToUpperInvariant())ValueIndex failed with error $code"
    }
}

function Get-WOHibernation {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [Microsoft.Win32.RegistryKey]$Root
    )
    foreach ($name in 'HibernateEnabled', 'HibernateEnabledDefault') {
        $value = Get-WORegistryValue -Root $Root -Path 'SYSTEM\CurrentControlSet\Control\Power' -Name $name
        if ($value.present) {
            $state = if ($value.data -eq '0') { 'disabled' } else { 'enabled' }
            return [PSCustomObject]@{ present = $true; type = $null; data = $state }
        }
    }
    [PSCustomObject]@{ present = $false; type = $null; data = $null }
}

function Set-WOHibernation {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('enabled', 'disabled')]
        [string]$State
    )
    $argument = if ($State -eq 'enabled') { 'on' } else { 'off' }
    $powercfg = Join-Path -Path $env:SystemRoot -ChildPath 'System32\powercfg.exe'
    $result = Invoke-WONativeCommand -FilePath $powercfg -ArgumentList @('/hibernate', $argument)
    if ($result.ExitCode -ne 0) {
        throw "powercfg.exe /hibernate $argument failed with exit code $($result.ExitCode): $($result.Output)"
    }
}
