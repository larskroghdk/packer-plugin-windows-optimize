#Requires -Version 7.4

<#
.SYNOPSIS
    Runs the checks and an independent Codex review on the staged changes.

.DESCRIPTION
    The pre-commit and pre-merge-commit hooks run this script, and the commit is blocked unless it exits 0.
    The staged content is exported to a temporary directory, so unstaged edits are neither checked nor reviewed. scripts/check.sh runs there first, and then Codex in a read-only sandbox.
    An approval is stored in .git/ai/reviews under the base tree and the staged tree, so it is valid for exactly that content. Critical and high findings always block, whatever verdict Codex gives.
    A failed check, a timeout, a missing CLI or an invalid answer blocks as well.

.PARAMETER Force
    Reviews again even when the staged changes are already approved.

.PARAMETER TimeoutSeconds
    How long the checks and the review may each take.

.EXAMPLE
    pwsh -NoProfile -File scripts/ai/Invoke-CodexReview.ps1

.NOTES
    Author  : Lars Krogh
    Version : 2.0.0
#>


[CmdletBinding()]
param(
    [switch]$Force,
    [ValidateRange(1, 7200)]
    [int]$TimeoutSeconds = 1200
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)

$maxDiffBytes = 400000
$emptyTree = '4b825dc642cb6eb9a060e54bf8d69288fbee4904'

function Invoke-Git {
    $output = & git -c core.quotepath=false @args
    if ($LASTEXITCODE -ne 0) {
        throw "git $($args -join ' ') failed with exit code $LASTEXITCODE"
    }
    $output
}

function Get-StagedTree {
    $base = & git rev-parse --verify --quiet 'HEAD^{tree}'
    [PSCustomObject]@{ Base = $base ? $base : $emptyTree; Staged = Invoke-Git write-tree }
}

function Invoke-Program {
    param(
        [string]$Name,
        [string[]]$ArgumentList,
        [string]$Directory,
        [int]$Timeout,
        [string]$InputText = ''
    )
    $program = Get-Command -Name $Name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $program) {
        throw "$Name is not installed or not on PATH"
    }
    $file = Join-Path $work ([guid]::NewGuid().ToString('N'))
    [IO.File]::WriteAllText("$file.in", $InputText)
    $start = @{
        FilePath               = $program.Source
        ArgumentList           = $ArgumentList | ForEach-Object { $_ -match '\s' ? "`"$_`"" : $_ }
        WorkingDirectory       = $Directory
        RedirectStandardInput  = "$file.in"
        RedirectStandardOutput = "$file.out"
        RedirectStandardError  = "$file.err"
        NoNewWindow            = $true
        PassThru               = $true
    }
    $process = Start-Process @start
    $null = $process.Handle
    if (-not $process.WaitForExit($Timeout * 1000)) {
        $process.Kill($true)
        throw "$Name timed out after $Timeout seconds"
    }
    [PSCustomObject]@{ ExitCode = $process.ExitCode; Output = (Get-Content -LiteralPath "$file.out", "$file.err" -Raw) -join "`n" }
}

function Get-CodexReview {
    param(
        [string]$Snapshot,
        [string[]]$ChangedFile,
        [string]$Diff,
        [int]$Timeout
    )
    $checks = @(, @('scripts/check.sh'))
    if ($ChangedFile -match '^(scripts/ai|test/ai|\.githooks)/') {
        $checks += , @('scripts/check.sh', 'agent-tooling')
    }
    foreach ($check in $checks) {
        Write-Information "Running $check" -InformationAction Continue
        $run = Invoke-Program -Name 'sh' -ArgumentList $check -Directory $Snapshot -Timeout $Timeout
        if ($run.ExitCode -ne 0) {
            throw "a check failed:`n$($run.Output)"
        }
    }
    Write-Information 'Waiting for the Codex review' -InformationAction Continue
    $schema = Join-Path $Snapshot 'scripts/ai/review-schema.json'
    $answer = Join-Path $work 'review.json'
    $prompt = @(
        Get-Content -LiteralPath (Join-Path $Snapshot 'scripts/ai/review-prompt.md') -Raw
        '<changed_files>', $ChangedFile, '</changed_files>', '<diff>', $Diff, '</diff>'
    ) | ForEach-Object { $_ }
    $arguments = 'exec', '--sandbox', 'read-only', '--ephemeral', '--skip-git-repo-check', '-C', $Snapshot, '--output-schema', $schema, '-o', $answer, '-'
    $run = Invoke-Program -Name 'codex' -ArgumentList $arguments -Directory $Snapshot -Timeout $Timeout -InputText ($prompt -join "`n")
    if ($run.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $answer)) {
        throw "Codex exited with code $($run.ExitCode):`n$(($run.Output -split "`n" | Select-Object -Last 5) -join "`n")"
    }
    $json = Get-Content -LiteralPath $answer -Raw
    if (-not $json -or -not (Test-Json -Json $json -SchemaFile $schema -ErrorAction SilentlyContinue)) {
        throw 'the answer from Codex does not match the review schema'
    }
    $json | ConvertFrom-Json
}

$work = Join-Path ([IO.Path]::GetTempPath()) "codex-review-$([guid]::NewGuid().ToString('N'))"
try {
    if ($env:AI_AGENT_ACTIVE) {
        throw 'an agent process started this script, and agents may not start other agents or commit'
    }
    Set-Location -LiteralPath (Invoke-Git rev-parse --show-toplevel)
    $tree = Get-StagedTree
    if ($tree.Base -eq $tree.Staged) {
        'Nothing is staged.'
        exit 0
    }
    $records = Join-Path (Invoke-Git rev-parse --path-format=absolute --git-common-dir) 'ai/reviews'
    $recordPath = Join-Path $records "$($tree.Base)-$($tree.Staged).json"
    $record = if (-not $Force -and (Test-Path -LiteralPath $recordPath)) { Get-Content -LiteralPath $recordPath -Raw | ConvertFrom-Json }
    if (-not $record -or -not $record.approved) {
        $null = New-Item -ItemType Directory -Path $work
        $snapshot = Join-Path $work 'snapshot'
        Invoke-Git archive --format=zip -o "$snapshot.zip" $tree.Staged
        Expand-Archive -LiteralPath "$snapshot.zip" -DestinationPath $snapshot
        Invoke-Git diff --no-color --no-ext-diff --no-textconv --find-renames "--output=$work/diff" $tree.Base $tree.Staged
        if ((Get-Item -LiteralPath "$work/diff").Length -gt $maxDiffBytes) {
            throw "the diff is larger than $maxDiffBytes bytes; split it into smaller commits"
        }
        $review = @{
            Snapshot    = $snapshot
            ChangedFile = @(Invoke-Git diff --name-only --no-renames $tree.Base $tree.Staged)
            Diff        = Get-Content -LiteralPath "$work/diff" -Raw
            Timeout     = $TimeoutSeconds
        }
        $inherited = Get-Item -Path Env:* | Where-Object Name -In (@(Invoke-Git rev-parse --local-env-vars) + 'GH_TOKEN' + 'GITHUB_TOKEN')
        $inherited | ForEach-Object { Remove-Item -LiteralPath "Env:$($_.Name)" }
        $env:AI_AGENT_ACTIVE = '1'
        $answer = Get-CodexReview @review
        $inherited | ForEach-Object { Set-Item -LiteralPath "Env:$($_.Name)" -Value $_.Value }
        $blocking = @($answer.findings | Where-Object severity -In 'critical', 'high')
        $record = [PSCustomObject]@{
            approved    = $answer.verdict -eq 'approve' -and $blocking.Count -eq 0
            summary     = $answer.summary
            findings    = $answer.findings
            reviewed_at = [DateTime]::UtcNow.ToString('o')
        }
        $null = New-Item -ItemType Directory -Path $records -Force
        $record | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $recordPath
    }
    "Codex review: $($record.approved ? 'APPROVED' : 'REJECTED')"
    $record.summary
    foreach ($finding in $record.findings) {
        "  [$($finding.severity.ToUpperInvariant())] $($finding.file):$($finding.line) $($finding.title)"
        "      Impact: $($finding.impact)"
        "      Fix:    $($finding.remediation)"
    }
    if (-not $record.approved) {
        exit 1
    }
    if ((Get-StagedTree).Staged -ne $tree.Staged) {
        throw 'the staged changes changed during the review; commit again'
    }
}
catch {
    "Blocked: $($_.Exception.Message)"
    exit 1
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
