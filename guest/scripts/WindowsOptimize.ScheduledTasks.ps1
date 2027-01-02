#Requires -Version 5.1

<#
.SYNOPSIS
    Reads and sets the enabled state of scheduled tasks.

.DESCRIPTION
    Dot-sourced by Invoke-WindowsOptimize.ps1. Tasks are addressed by their full folder path
    and name, never by name alone, so a task with the same name in another folder is never
    touched.

.EXAMPLE
    . .\WindowsOptimize.ScheduledTasks.ps1

.NOTES
    Author  : Lars Krogh
    Version : 1.0.2
#>


function Get-WOScheduledTaskState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidatePattern('^\\.*\\$')]
        [string]$TaskPath,
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$TaskName
    )
    try {
        $task = Get-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -ErrorAction Stop
    }
    catch {
        if ($_.CategoryInfo.Category -eq [System.Management.Automation.ErrorCategory]::ObjectNotFound) {
            return [PSCustomObject]@{ present = $false; type = $null; data = $null }
        }
        throw
    }
    $state = if ($task.Settings.Enabled) { 'enabled' } else { 'disabled' }
    [PSCustomObject]@{ present = $true; type = $null; data = $state }
}

function Set-WOScheduledTaskState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidatePattern('^\\.*\\$')]
        [string]$TaskPath,
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$TaskName,
        [Parameter(Mandatory)]
        [ValidateSet('enabled', 'disabled')]
        [string]$State
    )
    if ($State -eq 'disabled') {
        $null = Disable-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -ErrorAction Stop
    }
    else {
        $null = Enable-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -ErrorAction Stop
    }
}
