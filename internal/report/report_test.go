package report

import (
	"strings"
	"testing"

	"github.com/larskroghdk/packer-plugin-windows-optimize/internal/facts"
	"github.com/larskroghdk/packer-plugin-windows-optimize/internal/plan"
)

// TestSummaryLinesLeaveOutUnknownParts checks the first summary lines of runs
// that know only part of the system or have no profile.
//
// Author: Lars Krogh
// Version: 1.0.0
func TestSummaryLinesLeaveOutUnknownParts(t *testing.T) {
	detected := &facts.Facts{OS: facts.OS{ProductName: "Windows Server 2022 Datacenter", EditionID: "ServerDatacenter", Major: 10, Build: 20348, UBR: 2700}}
	release := &facts.Release{Name: "Windows Server 2022", Installation: facts.InstallationServerDesktop}
	tests := map[string]struct {
		in   Input
		want []string
	}{
		"apply": {
			Input{Mode: ModeApply, Profile: "vdi", Facts: detected, Release: release},
			[]string{"System:     Windows Server 2022 (ServerDatacenter, server_desktop, build 10.0.20348.2700)", "Mode:       apply, profile vdi"},
		},
		"rollback has no profile": {
			Input{Mode: ModeRollback, Facts: detected, Release: release, Rollback: &plan.Rollback{}},
			[]string{"System:     Windows Server 2022 (ServerDatacenter, server_desktop, build 10.0.20348.2700)", "Mode:       rollback"},
		},
		"unsupported release": {
			Input{Mode: ModeApply, Profile: "vdi", Facts: detected},
			[]string{"System:     Windows Server 2022 Datacenter (ServerDatacenter, build 10.0.20348.2700)", "Mode:       apply, profile vdi"},
		},
		"detection failed": {
			Input{Mode: ModeApply, Profile: "vdi"},
			[]string{"System:     not detected", "Mode:       apply, profile vdi"},
		},
	}
	for name, tc := range tests {
		got := Build(tc.in).SummaryLines()[:2]
		if strings.Join(got, "\n") != strings.Join(tc.want, "\n") {
			t.Errorf("%s:\n%s\nwant\n%s", name, strings.Join(got, "\n"), strings.Join(tc.want, "\n"))
		}
	}
}
