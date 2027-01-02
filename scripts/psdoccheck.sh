#!/bin/sh

set -eu
cd "$(dirname "$0")/.."

problems=$(find guest test scripts -name '*.ps1' -exec awk '
    function finish() { if (file != "" && !synopsis) print file ": no comment-based help with .SYNOPSIS" }
    FNR == 1 { finish(); file = FILENAME; synopsis = 0; in_help = 0 }
    /^[[:space:]]*<#/ { in_help = 1 }
    in_help && /^[[:space:]]*\.SYNOPSIS[[:space:]]*$/ { synopsis = 1 }
    /#>/ { in_help = 0 }
    END { finish() }
' {} +)

if [ -n "$problems" ]; then
    echo "PowerShell scripts need comment-based help (INVARIANTS.md I19):"
    echo "$problems"
    exit 1
fi
