#Requires -Version 5.1

<#
.SYNOPSIS
    Reads, replaces and deletes the rollback journal.

.DESCRIPTION
    Dot-sourced by Invoke-WindowsOptimize.ps1. The journal holds the original values a
    rollback writes back, so only administrators may change it and a failed write must never
    cost the old journal. Its content is decided by the plugin.

.EXAMPLE
    . .\WindowsOptimize.Journal.ps1

.NOTES
    Author  : Lars Krogh
    Version : 1.0.0
#>

function Get-WOJournalPath {
    [CmdletBinding()]
    [OutputType([string])]
    param()
    Join-Path -Path $env:ProgramData -ChildPath 'packer-plugin-windows-optimize\journal.json'
}

function Assert-WOJournalDirectory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )
    $item = Get-Item -LiteralPath $Path -Force
    if (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "The journal directory $Path is not a plain directory"
    }
    $sidType = [System.Security.Principal.SecurityIdentifier]
    $administrators = 'S-1-5-18', 'S-1-5-32-544'
    $acl = Get-Acl -LiteralPath $Path
    $owner = $acl.GetOwner($sidType).Value
    if ($owner -notin ($administrators + [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value)) {
        throw "The journal directory $Path is owned by $owner, not by SYSTEM or Administrators"
    }
    if (-not $acl.AreAccessRulesProtected) {
        throw "The journal directory $Path inherits access from its parent directory"
    }
    foreach ($rule in $acl.GetAccessRules($true, $true, $sidType)) {
        if ($rule.AccessControlType -eq 'Allow' -and $rule.IdentityReference.Value -notin $administrators) {
            throw "The journal directory $Path gives access to $($rule.IdentityReference.Value), not only to SYSTEM and Administrators"
        }
    }
}

function Initialize-WOJournalDirectory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )
    $acl = New-Object System.Security.AccessControl.DirectorySecurity
    $acl.SetAccessRuleProtection($true, $false)
    $inherit = [System.Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
    foreach ($sid in 'S-1-5-18', 'S-1-5-32-544') {
        $identity = New-Object System.Security.Principal.SecurityIdentifier ($sid)
        $rule = New-Object System.Security.AccessControl.FileSystemAccessRule ($identity, 'FullControl', $inherit, 'None', 'Allow')
        $acl.AddAccessRule($rule)
    }
    $null = [IO.Directory]::CreateDirectory($Path, $acl)
    Assert-WOJournalDirectory -Path $Path
    $acl.SetOwner((New-Object System.Security.Principal.SecurityIdentifier ('S-1-5-32-544')))
    Set-Acl -LiteralPath $Path -AclObject $acl
}

function Move-WOJournalFile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Source,
        [Parameter(Mandatory)]
        [string]$Destination
    )
    if (Test-Path -LiteralPath $Destination -PathType Leaf) {
        [IO.File]::Replace($Source, $Destination, [NullString]::Value)
    }
    else {
        [IO.File]::Move($Source, $Destination)
    }
}

function Read-WOJournal {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )
    $directory = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $directory)) {
        return ''
    }
    Assert-WOJournalDirectory -Path $directory
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return ''
    }
    [IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8)
}

function Write-WOJournal {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path,
        [Parameter(Mandatory)]
        [string]$Source
    )
    Initialize-WOJournalDirectory -Path (Split-Path -Parent $Path)
    $temporary = "$Path.tmp"
    Copy-Item -LiteralPath $Source -Destination $temporary -Force
    Move-WOJournalFile -Source $temporary -Destination $Path
}

function Remove-WOJournal {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )
    $directory = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $directory)) {
        return $false
    }
    Assert-WOJournalDirectory -Path $directory
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return $false
    }
    Remove-Item -LiteralPath $Path -Force
    $true
}
