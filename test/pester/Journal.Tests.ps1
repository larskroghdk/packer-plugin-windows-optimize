#Requires -Version 5.1

<#
.SYNOPSIS
    Pester tests for WindowsOptimize.Journal.ps1.

.DESCRIPTION
    Checks that a failed replacement keeps the old journal, and which journal directories are
    trusted. The access control lists are built in memory, so no elevation is needed.

.EXAMPLE
    Invoke-Pester -Path .\test\pester\Journal.Tests.ps1

.NOTES
    Author  : Lars Krogh
    Version : 1.0.0
#>


BeforeAll {
    . (Join-Path -Path $PSScriptRoot -ChildPath '..\..\guest\scripts\WindowsOptimize.Journal.ps1')
    function New-TestAcl {
        param(
            [string]$Owner = 'S-1-5-32-544',
            [string[]]$Allowed = @('S-1-5-18', 'S-1-5-32-544'),
            [switch]$Inherit
        )
        $acl = New-Object System.Security.AccessControl.DirectorySecurity
        $acl.SetAccessRuleProtection(-not $Inherit, $false)
        $acl.SetOwner((New-Object System.Security.Principal.SecurityIdentifier ($Owner)))
        foreach ($sid in $Allowed) {
            $identity = New-Object System.Security.Principal.SecurityIdentifier ($sid)
            $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule ($identity, 'FullControl', 'Allow')))
        }
        $acl
    }
}

Describe 'Move-WOJournalFile' {
    BeforeEach {
        $script:source = Join-Path -Path $TestDrive -ChildPath 'journal.json.tmp'
        $script:journal = Join-Path -Path $TestDrive -ChildPath 'journal.json'
        [IO.File]::WriteAllText($source, 'new')
        Remove-Item -LiteralPath $journal -ErrorAction SilentlyContinue
    }
    It 'creates the journal when there is none' {
        Move-WOJournalFile -Source $source -Destination $journal
        [IO.File]::ReadAllText($journal) | Should -Be 'new'
        Test-Path -LiteralPath $source | Should -BeFalse
    }
    It 'replaces an existing journal' {
        [IO.File]::WriteAllText($journal, 'old')
        Move-WOJournalFile -Source $source -Destination $journal
        [IO.File]::ReadAllText($journal) | Should -Be 'new'
        Test-Path -LiteralPath $source | Should -BeFalse
    }
    It 'keeps the old journal when the replacement fails' {
        [IO.File]::WriteAllText($journal, 'old')
        $lock = [IO.File]::Open($source, 'Open', 'Read', 'Read')
        try {
            { Move-WOJournalFile -Source $source -Destination $journal } | Should -Throw
        }
        finally {
            $lock.Dispose()
        }
        [IO.File]::ReadAllText($journal) | Should -Be 'old'
    }
}

Describe 'Assert-WOJournalDirectory' {
    It 'accepts a directory that only SYSTEM and Administrators can use' {
        Mock Get-Acl { New-TestAcl }
        { Assert-WOJournalDirectory -Path $TestDrive } | Should -Not -Throw
    }
    It 'accepts a directory that the build user owns' {
        Mock Get-Acl { New-TestAcl -Owner ([System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value) }
        { Assert-WOJournalDirectory -Path $TestDrive } | Should -Not -Throw
    }
    It 'refuses a directory that someone else owns' {
        Mock Get-Acl { New-TestAcl -Owner 'S-1-5-32-545' }
        { Assert-WOJournalDirectory -Path $TestDrive } | Should -Throw '*is owned by S-1-5-32-545*'
    }
    It 'refuses a directory that other accounts can use' {
        Mock Get-Acl { New-TestAcl -Allowed 'S-1-5-18', 'S-1-5-32-544', 'S-1-5-32-545' }
        { Assert-WOJournalDirectory -Path $TestDrive } | Should -Throw '*gives access to S-1-5-32-545*'
    }
    It 'refuses a directory that inherits access from ProgramData' {
        Mock Get-Acl { New-TestAcl -Inherit }
        { Assert-WOJournalDirectory -Path $TestDrive } | Should -Throw '*inherits access*'
    }
}

Describe 'Read-WOJournal and Remove-WOJournal' {
    BeforeEach {
        $script:directory = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        $script:journal = Join-Path -Path $directory -ChildPath 'journal.json'
    }
    It 'treats a missing directory as an empty journal' {
        Read-WOJournal -Path $journal | Should -BeExactly ''
        Remove-WOJournal -Path $journal | Should -BeFalse
    }
    It 'reads and deletes the journal in a trusted directory' {
        Mock Get-Acl { New-TestAcl }
        $null = New-Item -ItemType Directory -Path $directory
        [IO.File]::WriteAllText($journal, '{"schema_version":1}')
        Read-WOJournal -Path $journal | Should -BeExactly '{"schema_version":1}'
        Remove-WOJournal -Path $journal | Should -BeTrue
        Read-WOJournal -Path $journal | Should -BeExactly ''
    }
    It 'neither reads nor deletes the journal in an untrusted directory' {
        Mock Get-Acl { New-TestAcl -Inherit }
        $null = New-Item -ItemType Directory -Path $directory
        [IO.File]::WriteAllText($journal, 'planted')
        { Read-WOJournal -Path $journal } | Should -Throw '*inherits access*'
        { Remove-WOJournal -Path $journal } | Should -Throw '*inherits access*'
        [IO.File]::ReadAllText($journal) | Should -Be 'planted'
    }
}
