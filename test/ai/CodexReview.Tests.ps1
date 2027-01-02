#Requires -Version 7.4

<#
.SYNOPSIS
    Pester tests for the Codex review gate.

.DESCRIPTION
    Makes real commits in a throwaway repository with the hooks installed, FakeAgent.ps1 as codex and a check that fails when a file named FAIL exists.

.EXAMPLE
    Invoke-Pester -Path test/ai

.NOTES
    Author  : Lars Krogh
    Version : 2.0.0
#>

BeforeAll {
    $script:source = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
    $script:savedPath = $env:PATH
    $fake = Join-Path $PSScriptRoot 'FakeAgent.ps1'
    $script:bin = (New-Item -ItemType Directory -Path (Join-Path $TestDrive 'bin')).FullName
    if ($IsWindows) {
        Set-Content -LiteralPath (Join-Path $bin 'codex.cmd') -Value "@pwsh -NoProfile -File `"$fake`" %*"
    }
    else {
        Set-Content -LiteralPath (Join-Path $bin 'codex') -Value "#!/bin/sh`nexec pwsh -NoProfile -File '$fake' `"`$@`""
        & chmod +x (Join-Path $bin 'codex')
    }

    function Invoke-TestGit {
        $output = & git -C $repo @args 2>&1 | Out-String
        [PSCustomObject]@{ ExitCode = $LASTEXITCODE; Output = $output }
    }
    function Add-StagedFile {
        param([string]$Name = 'main.txt', [string]$Content = 'changed')
        Set-Content -LiteralPath (Join-Path $repo $Name) -Value $Content
        $null = Invoke-TestGit add -- $Name
    }
    function Get-CallCount {
        @(Get-Content -LiteralPath $env:FAKE_CODEX_LOG).Count
    }
}

AfterAll {
    $env:PATH = $savedPath
    Remove-Item Env:FAKE_CODEX_LOG, Env:FAKE_CODEX_MODE, Env:FAKE_CODEX_REPO -ErrorAction SilentlyContinue
}

Describe 'Codex review gate' {
    BeforeEach {
        $env:PATH = $bin + [IO.Path]::PathSeparator + $savedPath
        $env:AI_AGENT_ACTIVE = ''
        $script:repo = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = & git init -q -b main $repo
        $null = New-Item -ItemType Directory -Path (Join-Path $repo 'scripts')
        Copy-Item -LiteralPath (Join-Path $source 'scripts/ai') -Destination (Join-Path $repo 'scripts') -Recurse
        Copy-Item -LiteralPath (Join-Path $source '.githooks') -Destination $repo -Recurse
        $check = "#!/bin/sh`n[ -z `"`$GIT_INDEX_FILE`$GIT_DIR`$GH_TOKEN`" ] && [ ! -e FAIL ] && echo `"`$*`" >> '$($repo.Replace('\', '/'))-checks'`n"
        [IO.File]::WriteAllText((Join-Path $repo 'scripts/check.sh'), $check)
        $null = Invoke-TestGit config user.name 'Test'
        $null = Invoke-TestGit config user.email 'test@example.invalid'
        $null = Invoke-TestGit config core.autocrlf false
        Add-StagedFile -Content 'initial'
        $null = Invoke-TestGit add -A
        $null = Invoke-TestGit commit -q -m 'initial'
        $null = Invoke-TestGit config core.hooksPath .githooks
        $env:FAKE_CODEX_REPO = $repo
        $env:FAKE_CODEX_MODE = 'approve'
        $env:FAKE_CODEX_LOG = (New-Item -ItemType File -Path "$repo.log").FullName
    }
    It 'commits approved changes after a review in a read-only sandbox' {
        Add-StagedFile
        $result = Invoke-TestGit commit -m 'change'
        $result.ExitCode | Should -Be 0 -Because $result.Output
        $result.Output | Should -Match 'APPROVED'
        Get-Content -LiteralPath $env:FAKE_CODEX_LOG | Should -Match '^exec --sandbox read-only --ephemeral'
    }
    It 'blocks when Codex answers <Mode>' -ForEach @(
        @{ Mode = 'reject'; Message = '\[HIGH\] main.txt:1 Fake defect' }
        @{ Mode = 'approve-with-high'; Message = 'REJECTED' }
        @{ Mode = 'approve-and-stage'; Message = 'changed during the review' }
        @{ Mode = 'wrong-verdict'; Message = 'does not match the review schema' }
        @{ Mode = 'wrong-finding'; Message = 'does not match the review schema' }
        @{ Mode = 'empty'; Message = 'does not match the review schema' }
        @{ Mode = 'fail'; Message = 'exited with code 1' }
    ) {
        $env:FAKE_CODEX_MODE = $Mode
        Add-StagedFile
        $result = Invoke-TestGit commit -m 'blocked'
        $result.ExitCode | Should -Not -Be 0
        $result.Output | Should -Match $Message
        (Invoke-TestGit log --format=%s).Output.Trim() | Should -Be 'initial'
    }
    It 'blocks when Codex does not answer in time' {
        $env:FAKE_CODEX_MODE = 'hang'
        Add-StagedFile
        Push-Location $repo
        $output = & pwsh -NoProfile -File scripts/ai/Invoke-CodexReview.ps1 -TimeoutSeconds 10 | Out-String
        $exitCode = $LASTEXITCODE
        Pop-Location
        $exitCode | Should -Be 1
        $output | Should -Match 'codex timed out after 10 seconds'
    }
    It 'blocks when Codex is not installed' {
        $separator = [IO.Path]::PathSeparator
        $env:PATH = ($savedPath -split $separator | Where-Object { $_ -and -not (Get-ChildItem -Path (Join-Path $_ 'codex*') -ErrorAction SilentlyContinue) }) -join $separator
        Add-StagedFile
        $result = Invoke-TestGit commit -m 'blocked'
        $result.ExitCode | Should -Not -Be 0
        $result.Output | Should -Match 'codex is not installed'
    }
    It 'does not ask Codex when a check fails' {
        Add-StagedFile -Name 'FAIL'
        $result = Invoke-TestGit commit -m 'blocked'
        $result.ExitCode | Should -Not -Be 0
        $result.Output | Should -Match 'a check failed'
        Get-CallCount | Should -Be 0
    }
    It 'runs the tooling tests only when the tooling changes' {
        Add-StagedFile
        $null = Invoke-TestGit commit -m 'change'
        @(Get-Content -LiteralPath "$repo-checks") | Should -Be @('')
        Add-StagedFile -Name 'scripts/ai/note.txt'
        $null = Invoke-TestGit commit -m 'tooling'
        @(Get-Content -LiteralPath "$repo-checks") | Should -Be @('', '', 'agent-tooling')
    }
    It 'reviews only what is committed, without the variables of the hook' {
        Add-StagedFile
        Set-Content -LiteralPath (Join-Path $repo 'FAIL') -Value 'untracked'
        $env:GH_TOKEN = 'secret'
        try {
            $result = Invoke-TestGit commit -m 'path-limited' -- main.txt
        }
        finally {
            Remove-Item Env:GH_TOKEN
        }
        $result.ExitCode | Should -Be 0 -Because $result.Output
    }
    It 'reuses an approval only for the same content' {
        Add-StagedFile -Content 'first'
        $null = Invoke-TestGit commit -m 'first'
        $null = Invoke-TestGit reset -q --soft HEAD~1
        (Invoke-TestGit commit -m 'first again').ExitCode | Should -Be 0
        Get-CallCount | Should -Be 1
        Add-StagedFile -Content 'second'
        (Invoke-TestGit commit -m 'second').ExitCode | Should -Be 0
        Get-CallCount | Should -Be 2
    }
    It 'reviews an automatic merge' {
        $null = Invoke-TestGit switch -q -c feature
        Add-StagedFile -Name 'feature.txt'
        $null = Invoke-TestGit commit -m 'feature'
        $null = Invoke-TestGit switch -q main
        Add-StagedFile
        $null = Invoke-TestGit commit -m 'main'
        $result = Invoke-TestGit merge --no-ff --no-edit feature
        $result.ExitCode | Should -Be 0 -Because $result.Output
        Get-CallCount | Should -Be 3
    }
    It 'refuses to run for an agent process' {
        Add-StagedFile
        $env:AI_AGENT_ACTIVE = '1'
        $result = Invoke-TestGit commit -m 'blocked'
        $result.ExitCode | Should -Not -Be 0
        $result.Output | Should -Match 'an agent process started this script'
        Get-CallCount | Should -Be 0
    }
}
