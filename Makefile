GOPATH              := $(shell go env GOPATH | tr '\\' '/')
GORELEASER_VERSION  := 2.18.2
PACKER_SDC_VERSION  := $(shell go list -m -f '{{.Version}}' github.com/hashicorp/packer-plugin-sdk)
GORELEASER          ?= $(GOPATH)/bin/goreleaser
PACKER_SDC          ?= $(GOPATH)/bin/packer-sdc
PWSH                ?= pwsh
PACKER              ?= packer
API_VERSION          = $(shell go run . describe 2>/dev/null | sed -n 's/.*"api_version":"\([^"]*\)".*/\1/p')

.PHONY: check test-ai test-integration fmt generate generate-check catalog init build release-snapshot release clean

check:
	sh scripts/check.sh

test-ai:
	sh scripts/check.sh agent-tooling

test-integration:
	go test -tags integration -v -count=1 -timeout 90m ./test/integration

fmt:
	gofmt -w .
	$(PWSH) -NoProfile -Command '$$ErrorActionPreference = "Stop"; Get-ChildItem guest/scripts, test/pester -Filter *.ps1 -Recurse | ForEach-Object { $$old = [IO.File]::ReadAllText($$_.FullName); $$new = Invoke-Formatter -ScriptDefinition $$old -Settings ./PSScriptAnalyzerSettings.psd1; if ($$new -cne $$old) { [IO.File]::WriteAllText($$_.FullName, $$new) } }'
	$(PACKER) fmt -recursive examples
	$(PACKER) fmt -recursive test/integration

generate: $(PACKER_SDC)
	cd provisioner && GOFILE=config.go GOPACKAGE=provisioner $(PACKER_SDC) mapstructure-to-hcl2 -type Config
	gofmt -w provisioner/config.hcl2spec.go

generate-check: generate
	git diff --exit-code provisioner/config.hcl2spec.go || (echo 'provisioner/config.hcl2spec.go is stale: run make generate and commit it'; exit 1)

catalog:
	go run ./cmd/catalogdoc

init: $(PACKER_SDC)
	go mod download

$(GORELEASER):
	GOTOOLCHAIN=auto go install github.com/goreleaser/goreleaser/v2@v$(GORELEASER_VERSION)

$(PACKER_SDC):
	go install github.com/hashicorp/packer-plugin-sdk/cmd/packer-sdc@$(PACKER_SDC_VERSION)

build: $(GORELEASER)
	API_VERSION="$(API_VERSION)" $(GORELEASER) build --skip=validate --clean --single-target

release-snapshot: $(GORELEASER)
	API_VERSION="$(API_VERSION)" $(GORELEASER) release --snapshot --skip=publish,sign --clean

release: $(GORELEASER)
	API_VERSION="$(API_VERSION)" $(GORELEASER) release --clean

clean:
	rm -rf dist reports windows-optimize-report-*.json
