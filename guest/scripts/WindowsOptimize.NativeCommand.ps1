#Requires -Version 5.1

<#
.SYNOPSIS
    Runs external programs without Windows PowerShell 5.1 stderr pitfalls.

.DESCRIPTION
    Dot-sourced by Invoke-WindowsOptimize.ps1 before the other parts. Used to call sc.exe
    for delayed-start service configuration and powercfg.exe for hibernation.

.EXAMPLE
    . .\WindowsOptimize.NativeCommand.ps1

.NOTES
    Author  : Lars Krogh
    Version : 1.0.0
#>


function Invoke-WONativeCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$FilePath,
        [Parameter(Mandatory)]
        [string[]]$ArgumentList
    )
    $ErrorActionPreference = 'Continue'
    $lines = & $FilePath @ArgumentList 2>&1 | ForEach-Object {
        if ($_ -is [System.Management.Automation.ErrorRecord]) { $_.Exception.Message } else { [string]$_ }
    }
    [PSCustomObject]@{
        ExitCode = $LASTEXITCODE
        Output   = (@($lines) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join ' '
    }
}
