#Requires -Version 7.4

<#
.SYNOPSIS
    Stands in for the Codex CLI in the tests of the review gate.

.DESCRIPTION
    Logs each call to FAKE_CODEX_LOG and answers as FAKE_CODEX_MODE says.

.NOTES
    Author  : Lars Krogh
    Version : 2.0.0
#>

$ErrorActionPreference = 'Stop'
$output = $args[[Array]::IndexOf($args, '-o') + 1]
Add-Content -LiteralPath $env:FAKE_CODEX_LOG -Value ($args -join ' ')
if ([Console]::In.ReadToEnd() -notmatch '<diff>') {
    throw 'no diff on standard input'
}
$high = '{"severity":"high","file":"main.txt","line":1,"title":"Fake defect","impact":"Breaks.","remediation":"Fix it."}'
$answer = switch ($env:FAKE_CODEX_MODE) {
    'approve' { '{"verdict":"approve","summary":"Correct.","findings":[]}' }
    'approve-and-stage' {
        Set-Content -LiteralPath (Join-Path $env:FAKE_CODEX_REPO 'late.txt') -Value 'late'
        & git -C $env:FAKE_CODEX_REPO add late.txt
        '{"verdict":"approve","summary":"Correct.","findings":[]}'
    }
    'approve-with-high' { "{`"verdict`":`"approve`",`"summary`":`"Approved anyway.`",`"findings`":[$high]}" }
    'reject' { "{`"verdict`":`"reject`",`"summary`":`"Defect.`",`"findings`":[$high]}" }
    'wrong-verdict' { '{"verdict":"maybe","summary":"Unsure.","findings":[]}' }
    'wrong-finding' { '{"verdict":"approve","summary":"Ok.","findings":[{"severity":"low"}]}' }
    'empty' { '' }
    'fail' { exit 1 }
    'hang' { Start-Sleep -Seconds 60 }
}
Set-Content -LiteralPath $output -Value $answer
