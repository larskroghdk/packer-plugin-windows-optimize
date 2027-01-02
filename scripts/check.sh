#!/bin/sh
set -u
cd "$(dirname "$0")/.." || exit 1

logs=$(mktemp -d)
trap 'rm -rf "$logs"' EXIT
wanted=" $* "
started=""

check() {
    name=$1
    shift
    case "$wanted" in
    "  ") [ "$name" != agent-tooling ] || return ;;
    *" $name "*) ;;
    *) return ;;
    esac
    started="$started $name"
    ("$@" >"$logs/$name" 2>&1 || touch "$logs/$name.failed") &
}

go_format() {
    files=$(gofmt -l .) && [ -z "$files" ] || {
        echo "Run gofmt on: $files"
        return 1
    }
}

staticcheck() {
    GOTOOLCHAIN=$(go env GOVERSION) go run honnef.co/go/tools/cmd/staticcheck@2025.1.1 ./...
}

hcl_format() {
    packer fmt -check -recursive examples && packer fmt -check -recursive test/integration
}

analyzer() {
    pwsh -NoProfile -Command '
        $ErrorActionPreference = "Stop"
        $found = @("guest/scripts", "test/pester" | ForEach-Object { Invoke-ScriptAnalyzer -Path $_ -Recurse -Settings ./PSScriptAnalyzerSettings.psd1 })
        $found += "scripts/ai", "test/ai" | ForEach-Object { Invoke-ScriptAnalyzer -Path $_ -Recurse -Severity Warning, Error }
        $found | Format-Table ScriptName, Line, RuleName, Message -Wrap
        if ($found) { exit 1 }'
}

guest_test() {
    powershell.exe -NoProfile -ExecutionPolicy Bypass -Command '
        $ErrorActionPreference = "Stop"
        $env:PSModulePath = (Join-Path ([Environment]::GetFolderPath("MyDocuments")) "WindowsPowerShell\Modules") + ";" + [Environment]::GetEnvironmentVariable("PSModulePath", "Machine")
        Import-Module Pester -MinimumVersion 5.0
        $c = New-PesterConfiguration
        $c.Run.Path = "'"$1"'"
        $c.Run.Exit = $true
        $c.TestRegistry.Enabled = $false
        Invoke-Pester -Configuration $c'
}

agent_tooling() {
    pwsh -NoProfile -Command '
        $ErrorActionPreference = "Stop"
        Import-Module Pester -MinimumVersion 5.6.1
        $c = New-PesterConfiguration
        $c.Run.Path = "test/ai"
        $c.Run.Exit = $true
        $c.TestRegistry.Enabled = $false
        Invoke-Pester -Configuration $c'
}

check gofmt go_format
check go-mod-tidy go mod tidy -diff
check go-vet go vet ./...
check go-vet-integration go vet -tags integration ./test/integration
check go-test go test ./...
check staticcheck staticcheck
check govulncheck go run golang.org/x/vuln/cmd/govulncheck@v1.10.0 ./...
check doccheck go run ./cmd/doccheck .
check psdoccheck sh scripts/psdoccheck.sh
check catalog go run ./cmd/catalogdoc -check
check hcl-format hcl_format
check actionlint go run github.com/rhysd/actionlint/cmd/actionlint@v1.7.11 .github/workflows/*.yml
check analyzer analyzer
for file in test/pester/*.Tests.ps1; do
    check "guest-$(basename "$file" .Tests.ps1)" guest_test "$file"
done
check agent-tooling agent_tooling

if [ -z "$started" ]; then
    echo "No check is called$wanted" >&2
    exit 1
fi
wait
status=0
for name in $started; do
    if [ -e "$logs/$name.failed" ]; then
        status=1
        echo "FAILED  $name"
        sed 's/^/    /' "$logs/$name"
    else
        echo "ok      $name"
    fi
done
exit $status
