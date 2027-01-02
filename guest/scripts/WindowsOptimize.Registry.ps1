#Requires -Version 5.1

<#
.SYNOPSIS
    Reads, writes and removes values in the 64-bit HKLM registry view.

.DESCRIPTION
    Dot-sourced by Invoke-WindowsOptimize.ps1. All registry access goes through an
    explicit RegistryKey root, so a 32-bit process or WOW64 redirection can never change
    which view is touched.

.EXAMPLE
    . .\WindowsOptimize.Registry.ps1

.NOTES
    Author  : Lars Krogh
    Version : 1.0.1
#>


function Get-WORegistryRoot {
    [CmdletBinding()]
    [OutputType([Microsoft.Win32.RegistryKey])]
    param()
    [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
}

function ConvertTo-WOUInt32 {
    [CmdletBinding()]
    [OutputType([uint32])]
    param(
        [Parameter(Mandatory)]
        [int32]$Value
    )
    [BitConverter]::ToUInt32([BitConverter]::GetBytes($Value), 0)
}

function ConvertTo-WOInt32 {
    [CmdletBinding()]
    [OutputType([int32])]
    param(
        [Parameter(Mandatory)]
        [uint32]$Value
    )
    [BitConverter]::ToInt32([BitConverter]::GetBytes($Value), 0)
}

function Get-WORegistryValue {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [Microsoft.Win32.RegistryKey]$Root,
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Path,
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Name
    )
    $absent = [PSCustomObject]@{ present = $false; type = $null; data = $null }
    $key = $Root.OpenSubKey($Path, $false)
    if ($null -eq $key) {
        return $absent
    }
    try {
        if ($key.GetValueNames() -notcontains $Name) {
            return $absent
        }
        $kind = $key.GetValueKind($Name)
        $raw = $key.GetValue($Name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        switch ($kind) {
            ([Microsoft.Win32.RegistryValueKind]::DWord) {
                $type = 'REG_DWORD'
                $data = [string](ConvertTo-WOUInt32 -Value $raw)
            }
            ([Microsoft.Win32.RegistryValueKind]::String) {
                $type = 'REG_SZ'
                $data = [string]$raw
            }
            ([Microsoft.Win32.RegistryValueKind]::ExpandString) {
                $type = 'REG_EXPAND_SZ'
                $data = [string]$raw
            }
            default {
                $type = "REG_$($kind.ToString().ToUpperInvariant())"
                $data = ($raw | ForEach-Object { [string]$_ }) -join ','
            }
        }
        [PSCustomObject]@{ present = $true; type = $type; data = $data }
    }
    finally {
        $key.Dispose()
    }
}

function Set-WORegistryValue {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [Microsoft.Win32.RegistryKey]$Root,
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Path,
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Name,
        [Parameter(Mandatory)]
        [ValidateSet('REG_DWORD', 'REG_SZ')]
        [string]$Type,
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Data
    )
    $value = $Data
    if ($Type -eq 'REG_DWORD') {
        $value = ConvertTo-WOInt32 -Value ([uint32]::Parse($Data, [Globalization.CultureInfo]::InvariantCulture))
    }
    $key = $Root.CreateSubKey($Path, $true)
    if ($null -eq $key) {
        throw "Unable to open or create registry key HKLM\$Path"
    }
    try {
        if ($Type -eq 'REG_DWORD') {
            $key.SetValue($Name, $value, [Microsoft.Win32.RegistryValueKind]::DWord)
        }
        else {
            $key.SetValue($Name, $value, [Microsoft.Win32.RegistryValueKind]::String)
        }
    }
    finally {
        $key.Dispose()
    }
}

function Remove-WORegistryValue {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [Microsoft.Win32.RegistryKey]$Root,
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Path,
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Name
    )
    $key = $Root.OpenSubKey($Path, $true)
    if ($null -eq $key) {
        return
    }
    try {
        $key.DeleteValue($Name, $false)
    }
    finally {
        $key.Dispose()
    }
}
