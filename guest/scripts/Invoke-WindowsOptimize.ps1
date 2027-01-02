#Requires -Version 5.1

<#
.SYNOPSIS
    Runs one windows-optimize guest action and writes its result as JSON.

.DESCRIPTION
    Entry point that the Packer plugin starts over WinRM, once per action. It loads the
    WindowsOptimize.*.ps1 parts from its own directory, reads the JSON request from
    -InputPath when the action takes one, and writes the JSON result to -OutputPath.
    The script only detects, reads and writes state. Every decision is made by the plugin.
    Detect       collects operating system, session, WinRM and power facts.
    Probe        re-reads WinRM, the session and the boot time to check connectivity.
    Inspect      reads the current value of the requested targets.
    Apply        sets the requested targets to the requested values.
    ReadJournal  returns the rollback journal and its path.
    WriteJournal replaces the rollback journal with an uploaded file, or deletes it.
    Exits 0 when the action ran, even if individual targets failed. Exits 1 when the
    action itself failed, with the error on stderr.

.PARAMETER Action
    The action to run.

.PARAMETER InputPath
    JSON request file. Required by Inspect, Apply and WriteJournal.

.PARAMETER OutputPath
    Where the JSON result is written.

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Invoke-WindowsOptimize.ps1 -Action Detect -OutputPath C:\Windows\Temp\wo\01-detect-output.json

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Invoke-WindowsOptimize.ps1 -Action Inspect -InputPath C:\Windows\Temp\wo\03-inspect-input.json -OutputPath C:\Windows\Temp\wo\03-inspect-output.json

.OUTPUTS
    None. The result is written to -OutputPath. Progress lines go to stdout.

.NOTES
    Author  : Lars Krogh
    Version : 1.2.1
#>

[CmdletBinding()]
param (
    [Parameter(Mandatory)]
    [ValidateSet('Detect', 'Probe', 'Inspect', 'Apply', 'ReadJournal', 'WriteJournal')]
    [string]$Action,
    [Parameter()]
    [string]$InputPath,
    [Parameter(Mandatory)]
    [string]$OutputPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

trap {
    [Console]::Error.WriteLine("ERROR: $($_.Exception.Message)")
    [Console]::Error.WriteLine("ERROR: $($_.ScriptStackTrace)")
    exit 1
}

$scriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
foreach ($part in 'NativeCommand', 'Registry', 'Services', 'ScheduledTasks', 'Power', 'Facts', 'Journal') {
    . (Join-Path -Path $scriptRoot -ChildPath "WindowsOptimize.$part.ps1")
}

function Write-WOLog {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Message
    )
    [Console]::Out.WriteLine($Message)
}

function Read-WOInput {
    [CmdletBinding()]
    param(
        [Parameter()]
        [AllowEmptyString()]
        [string]$Path
    )
    if ([string]::IsNullOrEmpty($Path)) {
        throw 'This action requires -InputPath'
    }
    $parsed = [IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8) | ConvertFrom-Json
    $parsed
}

function Write-WOResult {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [string]$Path,
        [Parameter(Mandatory)]
        [object]$Result
    )
    $json = ConvertTo-Json -InputObject $Result -Depth 10 -Compress
    [IO.File]::WriteAllText($Path, $json, (New-Object System.Text.UTF8Encoding ($false)))
}

function Get-WOTargetState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [Microsoft.Win32.RegistryKey]$Root,
        [Parameter(Mandatory)]
        [object]$Target
    )
    switch ($Target.kind) {
        'registry' {
            return Get-WORegistryValue -Root $Root -Path $Target.path -Name $Target.name
        }
        'service' {
            return Get-WOServiceStartType -Root $Root -Name $Target.name
        }
        'scheduled_task' {
            return Get-WOScheduledTaskState -TaskPath $Target.path -TaskName $Target.name
        }
        'power_setting' {
            $params = @{
                Scheme      = $Target.scheme
                Subgroup    = $Target.subgroup
                Setting     = $Target.setting
                PowerSource = $Target.power_source
            }
            return Get-WOPowerSettingIndex @params
        }
        'power_scheme' {
            return [PSCustomObject]@{ present = $true; type = $null; data = Get-WOActivePowerScheme }
        }
        'hibernation' {
            return Get-WOHibernation -Root $Root
        }
    }
    throw "Unsupported target kind '$($Target.kind)'"
}

function Set-WOTargetState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [Microsoft.Win32.RegistryKey]$Root,
        [Parameter(Mandatory)]
        [object]$Target,
        [Parameter(Mandatory)]
        [object]$Want
    )
    switch ($Target.kind) {
        'registry' {
            if ($Want.present) {
                Set-WORegistryValue -Root $Root -Path $Target.path -Name $Target.name -Type $Want.type -Data $Want.data
            }
            else {
                Remove-WORegistryValue -Root $Root -Path $Target.path -Name $Target.name
            }
            return
        }
        'service' {
            Set-WOServiceStartType -Name $Target.name -StartType $Want.data
            return
        }
        'scheduled_task' {
            Set-WOScheduledTaskState -TaskPath $Target.path -TaskName $Target.name -State $Want.data
            return
        }
        'power_setting' {
            $params = @{
                Scheme      = $Target.scheme
                Subgroup    = $Target.subgroup
                Setting     = $Target.setting
                PowerSource = $Target.power_source
                Index       = [uint32]::Parse($Want.data, [Globalization.CultureInfo]::InvariantCulture)
            }
            Set-WOPowerSettingIndex @params
            return
        }
        'power_scheme' {
            Set-WOActivePowerScheme -Scheme $Want.data
            return
        }
        'hibernation' {
            Set-WOHibernation -State $Want.data
            return
        }
    }
    throw "Unsupported target kind '$($Target.kind)'"
}

function Invoke-WOInspect {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object[]]$Items
    )
    $root = Get-WORegistryRoot
    try {
        foreach ($item in $Items) {
            $state = $null
            $failure = $null
            try {
                $state = Get-WOTargetState -Root $root -Target $item.target
            }
            catch {
                $failure = $_.Exception.Message
            }
            [PSCustomObject]@{
                id      = $item.id
                present = if ($null -ne $state) { [bool]$state.present } else { $false }
                type    = if ($null -ne $state) { $state.type } else { $null }
                data    = if ($null -ne $state) { $state.data } else { $null }
                error   = $failure
            }
        }
    }
    finally {
        $root.Dispose()
    }
}

function Invoke-WOApply {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object[]]$Items
    )
    $root = Get-WORegistryRoot
    $results = New-Object System.Collections.Generic.List[object]
    $powerResults = New-Object System.Collections.Generic.List[object]
    try {
        foreach ($item in $Items) {
            $failure = $null
            try {
                Set-WOTargetState -Root $root -Target $item.target -Want $item.want
                Write-WOLog "Set $($item.id) = $(if ($item.want.present) { $item.want.data } else { '(absent)' })"
            }
            catch {
                $failure = $_.Exception.Message
                Write-WOLog "Failed to set $($item.id): $failure"
            }
            $result = [PSCustomObject]@{ id = $item.id; ok = ($null -eq $failure); error = $failure }
            $results.Add($result)
            if ($item.target.kind -eq 'power_setting' -and $result.ok) {
                $powerResults.Add([PSCustomObject]@{ scheme = $item.target.scheme; result = $result })
            }
        }
    }
    finally {
        $root.Dispose()
    }
    if ($powerResults.Count -gt 0) {
        try {
            $active = Get-WOActivePowerScheme
            $affected = @($powerResults | Where-Object { $_.scheme -eq $active })
            if ($affected.Count -gt 0) {
                Set-WOActivePowerScheme -Scheme $active
                Write-WOLog "Reactivated power scheme $active"
            }
        }
        catch {
            $failure = "the power setting was written but the active scheme could not be reactivated: $($_.Exception.Message)"
            foreach ($entry in $powerResults) {
                $entry.result.ok = $false
                $entry.result.error = $failure
            }
        }
    }
    $results
}

switch ($Action) {
    'Detect' {
        Write-WOResult -Path $OutputPath -Result (Get-WOSystemFact)
    }
    'Probe' {
        $winrm = $null
        $failure = $null
        try {
            $winrm = Get-WOWinRMConfiguration
        }
        catch {
            $failure = $_.Exception.Message
        }
        $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        Write-WOResult -Path $OutputPath -Result ([PSCustomObject]@{
                winrm     = $winrm
                session   = Get-WOSessionIdentity
                boot_time = Format-WOBootTime -OperatingSystem $os
                error     = $failure
            })
    }
    'Inspect' {
        $items = @(Read-WOInput -Path $InputPath)
        Write-WOResult -Path $OutputPath -Result ([PSCustomObject]@{ items = @(Invoke-WOInspect -Items $items) })
    }
    'Apply' {
        $items = @(Read-WOInput -Path $InputPath)
        Write-WOResult -Path $OutputPath -Result ([PSCustomObject]@{ items = @(Invoke-WOApply -Items $items) })
    }
    'ReadJournal' {
        $path = Get-WOJournalPath
        Write-WOResult -Path $OutputPath -Result ([PSCustomObject]@{ path = $path; content = (Read-WOJournal -Path $path) })
    }
    'WriteJournal' {
        $request = Read-WOInput -Path $InputPath
        $path = Get-WOJournalPath
        if (-not [string]::IsNullOrEmpty($request.source)) {
            Write-WOJournal -Path $path -Source $request.source
            Write-WOLog "Wrote the rollback journal $path"
        }
        elseif (Remove-WOJournal -Path $path) {
            Write-WOLog "Removed the rollback journal $path"
        }
        Write-WOResult -Path $OutputPath -Result ([PSCustomObject]@{ path = $path })
    }
}
exit 0
