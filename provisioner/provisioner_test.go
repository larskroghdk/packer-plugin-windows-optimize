package provisioner

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/hashicorp/packer-plugin-sdk/packer"
	"github.com/larskroghdk/packer-plugin-windows-optimize/internal/catalog"
	"github.com/larskroghdk/packer-plugin-windows-optimize/internal/facts"
	"github.com/larskroghdk/packer-plugin-windows-optimize/internal/plan"
	"github.com/larskroghdk/packer-plugin-windows-optimize/internal/report"
)

// shortNamesValue is the target of storage.short_names_off, which needs a
// restart.
const shortNamesValue = `registry:hklm\system\currentcontrolset\control\filesystem\ntfsdisable8dot3namecreation`

// provision prepares a provisioner with cfg and runs it against g.
func provision(t *testing.T, g *fakeGuest, cfg map[string]any) (*report.Report, error) {
	t.Helper()
	return provisionContext(context.Background(), t, g, cfg)
}

// provisionContext is provision with a context the test controls.
func provisionContext(ctx context.Context, t *testing.T, g *fakeGuest, cfg map[string]any) (*report.Report, error) {
	t.Helper()
	path := filepath.Join(t.TempDir(), "report.json")
	raw := map[string]any{"report_path": path}
	for k, v := range cfg {
		raw[k] = v
	}
	var p Provisioner
	if err := p.Prepare(raw); err != nil {
		t.Fatalf("Prepare: %v", err)
	}
	var out bytes.Buffer
	ui := &packer.BasicUi{Reader: strings.NewReader(""), Writer: &out, ErrorWriter: &out}
	runErr := p.Provision(ctx, ui, g, map[string]any{"ConnType": "winrm"})
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("the report was not written: %v\n%s", err, out.String())
	}
	var r report.Report
	if err := json.Unmarshal(data, &r); err != nil {
		t.Fatalf("decode report: %v", err)
	}
	return &r, runErr
}

// optimization returns the report entry for id.
func optimization(t *testing.T, r *report.Report, id string) report.Optimization {
	t.Helper()
	for _, o := range r.Optimizations {
		if o.ID == id {
			return o
		}
	}
	t.Fatalf("%s is not in the report", id)
	return report.Optimization{}
}

// TestProvisionDryRunChangesNothing checks that a dry run inspects but never
// writes the journal or applies anything.
func TestProvisionDryRunChangesNothing(t *testing.T) {
	g := newFakeGuest(t)
	r, err := provision(t, g, map[string]any{"profile": "vdi", "dry_run": true})
	if err != nil {
		t.Fatal(err)
	}
	if g.count("Apply") != 0 || g.count("WriteJournal") != 0 || len(g.values) != 0 {
		t.Errorf("dry run changed the guest: %v", g.actions)
	}
	if r.Mode != report.ModeDryRun || r.Summary.Pending == 0 || r.Summary.Applied != 0 {
		t.Errorf("report: mode %s, summary %+v", r.Mode, r.Summary)
	}
}

// TestProvisionApplyIsIdempotent applies the vdi profile, then runs it again
// and checks that the second run changes nothing and the journal keeps the
// first run's originals.
func TestProvisionApplyIsIdempotent(t *testing.T) {
	g := newFakeGuest(t)
	r, err := provision(t, g, map[string]any{"profile": "vdi"})
	if err != nil {
		t.Fatal(err)
	}
	if r.Summary.Applied == 0 || r.Summary.Failed != 0 || r.Summary.Pending != 0 {
		t.Fatalf("first run: %+v", r.Summary)
	}
	if r.Journal.Added == 0 || r.Journal.Entries != r.Journal.Added {
		t.Errorf("journal after first run: %+v", r.Journal)
	}
	if len(r.Connectivity) != 2 || !r.Connectivity[0].Passed || !r.Connectivity[1].Passed {
		t.Errorf("connectivity: %+v", r.Connectivity)
	}
	if g.facts.Power.ActiveScheme != catalog.SchemeHighPerformance {
		t.Errorf("active scheme %s", g.facts.Power.ActiveScheme)
	}
	journal := string(g.journal)

	applies := g.count("Apply")
	second, err := provision(t, g, map[string]any{"profile": "vdi"})
	if err != nil {
		t.Fatal(err)
	}
	if g.count("Apply") != applies {
		t.Error("the second run applied changes")
	}
	if second.Summary.Compliant != r.Summary.Applied || second.Summary.Applied != 0 {
		t.Errorf("second run: %+v, first applied %d", second.Summary, r.Summary.Applied)
	}
	if string(g.journal) != journal {
		t.Error("the second run rewrote the journal")
	}
	if second.Reboot.Required {
		t.Error("a run that changes nothing asked for a restart")
	}
}

// TestProvisionRollback applies the vdi profile, rolls it back, and checks
// that every target holds its original value and the journal is removed.
func TestProvisionRollback(t *testing.T) {
	g := newFakeGuest(t)
	before := map[string]catalog.Value{}
	applied, err := provision(t, g, map[string]any{"profile": "vdi"})
	if err != nil {
		t.Fatal(err)
	}
	j, err := plan.ParseJournal(g.journal)
	if err != nil {
		t.Fatal(err)
	}
	fresh := newFakeGuest(t)
	for _, e := range j.Entries {
		before[e.ID] = fresh.value(e.Target)
	}

	dry, err := provision(t, g, map[string]any{"rollback": true, "dry_run": true})
	if err != nil {
		t.Fatal(err)
	}
	if dry.Mode != report.ModeRollbackDryRun || dry.Rollback.Pending != len(j.Entries) || len(g.journal) == 0 {
		t.Fatalf("rollback dry run: %+v", dry.Rollback)
	}

	r, err := provision(t, g, map[string]any{"rollback": true})
	if err != nil {
		t.Fatal(err)
	}
	if r.Rollback == nil || r.Rollback.Restored != len(j.Entries) || r.Rollback.Failed != 0 {
		t.Fatalf("rollback: %+v (applied %d)", r.Rollback, applied.Summary.Applied)
	}
	for _, e := range j.Entries {
		if got := g.value(e.Target); got != before[e.ID] {
			t.Errorf("%s is %s after rollback, was %s", e.ID, got, before[e.ID])
		}
	}
	if len(g.journal) != 0 {
		t.Errorf("journal after a complete rollback: %s", g.journal)
	}
	if again, err := provision(t, g, map[string]any{"rollback": true}); err != nil || again.Rollback.Entries != 0 {
		t.Errorf("rollback with an empty journal: %v, %+v", err, again.Rollback)
	}
}

// TestProvisionRollbackKeepsFailedEntries checks that entries that cannot be
// restored stay in the journal and fail the build.
func TestProvisionRollbackKeepsFailedEntries(t *testing.T) {
	g := newFakeGuest(t)
	if _, err := provision(t, g, map[string]any{"profile": "recommended"}); err != nil {
		t.Fatal(err)
	}
	g.failApply["hibernation"] = "powercfg.exe failed"
	r, err := provision(t, g, map[string]any{"rollback": true})
	if err == nil || !strings.Contains(err.Error(), "kept in the journal") {
		t.Fatalf("error %v", err)
	}
	j, _ := plan.ParseJournal(g.journal)
	if r.Rollback.Failed != 1 || len(j.Entries) != 1 || j.Entries[0].ID != "hibernation" {
		t.Errorf("rollback %+v, remaining %+v", r.Rollback, j.Entries)
	}
}

// TestProvisionRollbackKeepsValuesRevertedByRestart checks that a restored
// value that the restart reverts keeps its journal entry, so the rollback can
// be run again.
func TestProvisionRollbackKeepsValuesRevertedByRestart(t *testing.T) {
	g := newFakeGuest(t)
	if _, err := provision(t, g, map[string]any{"profile": "custom", "include": []string{"storage.short_names_off"}}); err != nil {
		t.Fatal(err)
	}
	g.revertOnReboot[shortNamesValue] = g.values[shortNamesValue]
	cfg := map[string]any{"rollback": true, "reboot_if_required": true}
	r, err := provision(t, g, cfg)
	if err == nil || !strings.Contains(err.Error(), "kept in the journal") {
		t.Fatalf("error %v", err)
	}
	if j, _ := plan.ParseJournal(g.journal); len(j.Entries) != 1 || r.Journal.Entries != 1 {
		t.Fatalf("%d entries on the guest and %d in the report, want 1", len(j.Entries), r.Journal.Entries)
	}

	clear(g.revertOnReboot)
	if _, err := provision(t, g, cfg); err != nil {
		t.Fatal(err)
	}
	if len(g.journal) != 0 || g.values[shortNamesValue].Present {
		t.Errorf("after the second rollback: value %s, journal %s", g.values[shortNamesValue], g.journal)
	}
}

// TestProvisionRollbackKeepsJournalWhenWinRMRegresses checks that the journal
// is only reduced once WinRM is known to work.
func TestProvisionRollbackKeepsJournalWhenWinRMRegresses(t *testing.T) {
	g := newFakeGuest(t)
	if _, err := provision(t, g, nil); err != nil {
		t.Fatal(err)
	}
	journal := string(g.journal)
	g.breakWinRM = func(w *facts.WinRM) { w.Auth.Basic = false }
	if _, err := provision(t, g, map[string]any{"rollback": true}); err == nil {
		t.Fatal("the WinRM regression was not reported")
	}
	if string(g.journal) != journal {
		t.Errorf("the journal changed to %s", g.journal)
	}
}

// TestProvisionRollbackStopsWhenWinRMIsUnknown checks that a rollback changes
// nothing when the WinRM configuration could not be detected, and that its dry
// run still inspects the journal.
func TestProvisionRollbackStopsWhenWinRMIsUnknown(t *testing.T) {
	g := newFakeGuest(t)
	if _, err := provision(t, g, nil); err != nil {
		t.Fatal(err)
	}
	g.facts.WinRM = nil
	applies, writes := g.count("Apply"), g.count("WriteJournal")
	_, err := provision(t, g, map[string]any{"rollback": true, "fail_on_error": false})
	if err == nil || !strings.Contains(err.Error(), "no changes were made") {
		t.Errorf("error %v", err)
	}
	if g.count("Apply") != applies || g.count("WriteJournal") != writes {
		t.Errorf("the guest was changed: %v", g.actions)
	}
	r, err := provision(t, g, map[string]any{"rollback": true, "dry_run": true})
	if err != nil {
		t.Fatal(err)
	}
	if r.Rollback.Pending == 0 || !strings.Contains(strings.Join(r.Warnings, "\n"), "would stop") {
		t.Errorf("dry run: rollback %+v, warnings %v", r.Rollback, r.Warnings)
	}
}

// TestProvisionCancelStillCleansUp checks that the guest working directory is
// removed when the build is cancelled.
func TestProvisionCancelStillCleansUp(t *testing.T) {
	g := newFakeGuest(t)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	g.intercept = func(_ context.Context, command string) error {
		if strings.Contains(command, "-Action Inspect") {
			cancel()
		}
		return nil
	}
	if _, err := provisionContext(ctx, t, g, nil); !errors.Is(err, context.Canceled) {
		t.Fatalf("error %v", err)
	}
	if last := g.commands[len(g.commands)-1]; !strings.Contains(last, "Remove-Item") {
		t.Errorf("the last command was %s", last)
	}
}

// TestProvisionFailures checks that a change the guest rejects or does not
// persist fails the build, unless fail_on_error is false.
func TestProvisionFailures(t *testing.T) {
	mapsBroker := "service:mapsbroker"
	g := newFakeGuest(t)
	g.failApply[mapsBroker] = "Access is denied"
	r, err := provision(t, g, map[string]any{"profile": "vdi"})
	if err == nil || !strings.Contains(err.Error(), "1 optimizations failed") {
		t.Fatalf("error %v", err)
	}
	if o := optimization(t, r, "services.server_consumer"); o.Status != string(plan.StatusFailed) || !strings.Contains(o.Changes[0].Reason, "Access is denied") {
		t.Errorf("services.server_consumer: %+v", o)
	}
	if r.Summary.Applied == 0 {
		t.Error("one failure must not stop the other optimizations")
	}

	g = newFakeGuest(t)
	g.ignoreApply[mapsBroker] = true
	r, err = provision(t, g, map[string]any{"profile": "vdi", "fail_on_error": false})
	if err != nil {
		t.Fatalf("fail_on_error = false: %v", err)
	}
	if o := optimization(t, r, "services.server_consumer"); o.Status != string(plan.StatusFailed) || !strings.Contains(o.Changes[0].Reason, "verification failed") {
		t.Errorf("a change the guest reports but does not persist must fail verification: %+v", o)
	}
	if len(r.Warnings) == 0 {
		t.Error("the failure must be reported as a warning")
	}
}

// TestProvisionDetectsWinRMRegression checks that a change that breaks WinRM
// fails the build even with fail_on_error false.
func TestProvisionDetectsWinRMRegression(t *testing.T) {
	g := newFakeGuest(t)
	g.breakWinRM = func(w *facts.WinRM) { w.Auth.Basic = false }
	r, err := provision(t, g, map[string]any{"profile": "recommended", "fail_on_error": false})
	if err == nil || !strings.Contains(err.Error(), "WinRM Basic authentication was disabled") {
		t.Fatalf("error %v", err)
	}
	if len(r.Connectivity) != 1 || r.Connectivity[0].Passed {
		t.Errorf("connectivity: %+v", r.Connectivity)
	}
}

// TestProvisionProtectsWinRMDependencies checks that a service WinRM depends
// on is never changed, even when a profile selects it.
func TestProvisionProtectsWinRMDependencies(t *testing.T) {
	g := newFakeGuest(t)
	g.facts.WinRM.Dependencies = append(g.facts.WinRM.Dependencies, "MapsBroker")
	r, err := provision(t, g, map[string]any{"profile": "vdi"})
	if err != nil {
		t.Fatal(err)
	}
	o := optimization(t, r, "services.server_consumer")
	if o.Status != string(plan.StatusSkipped) || !strings.Contains(o.Reason, "WinRM service depends on MapsBroker") {
		t.Errorf("services.server_consumer: %s (%s)", o.Status, o.Reason)
	}
	for _, name := range []string{"mapsbroker", "lfsvc", "icssvc", "phonesvc"} {
		if _, set := g.values["service:"+name]; set {
			t.Errorf("%s was changed although its optimization was skipped", name)
		}
	}

}

// TestProvisionStopsWhenWinRMIsUnknown checks that nothing is changed when the
// WinRM configuration could not be detected, and that a dry run still reports
// the plan.
func TestProvisionStopsWhenWinRMIsUnknown(t *testing.T) {
	g := newFakeGuest(t)
	g.facts.WinRM = nil
	g.facts.Errors = []string{"winrm: access denied"}
	if _, err := provision(t, g, map[string]any{"profile": "vdi"}); err == nil || !strings.Contains(err.Error(), "no changes were made") {
		t.Errorf("error %v", err)
	}
	if g.count("Apply") != 0 || g.count("WriteJournal") != 0 {
		t.Errorf("the guest was changed: %v", g.actions)
	}
	servicesOnly := map[string]any{"profile": "custom", "include": []string{"services.server_consumer"}}
	if _, err := provision(t, g, servicesOnly); err == nil || !strings.Contains(err.Error(), "no changes were made") {
		t.Errorf("only protected optimizations selected: error %v", err)
	}
	r, err := provision(t, g, map[string]any{"profile": "vdi", "dry_run": true})
	if err != nil {
		t.Fatal(err)
	}
	if o := optimization(t, r, "services.server_consumer"); o.Status != string(plan.StatusSkipped) {
		t.Errorf("services.server_consumer: %s, want it skipped while the WinRM dependencies are unknown", o.Status)
	}
	if !strings.Contains(strings.Join(r.Warnings, "\n"), "would stop") {
		t.Errorf("warnings: %v", r.Warnings)
	}
}

// TestProvisionReboot checks that a restart is only performed when
// reboot_if_required is set, and that values a restart reverts fail the
// build.
func TestProvisionReboot(t *testing.T) {
	cfg := map[string]any{"profile": "custom", "include": []string{"storage.short_names_off"}}
	g := newFakeGuest(t)
	r, err := provision(t, g, cfg)
	if err != nil {
		t.Fatal(err)
	}
	if !r.Reboot.Required || r.Reboot.Performed || g.ran("shutdown.exe") {
		t.Errorf("without reboot_if_required: %+v", r.Reboot)
	}

	cfg["reboot_if_required"] = true
	g = newFakeGuest(t)
	r, err = provision(t, g, cfg)
	if err != nil {
		t.Fatal(err)
	}
	if !r.Reboot.Performed || !g.ran("shutdown.exe") || len(r.Connectivity) != 2 {
		t.Errorf("with reboot_if_required: %+v, checks %+v", r.Reboot, r.Connectivity)
	}

	g = newFakeGuest(t)
	g.revertOnReboot[shortNamesValue] = catalog.Value{}
	r, err = provision(t, g, cfg)
	if err == nil {
		t.Fatal("a value reverted by the restart must fail the build")
	}
	if o := optimization(t, r, "storage.short_names_off"); o.Status != string(plan.StatusFailed) {
		t.Errorf("storage.short_names_off: %s", o.Status)
	}
}

// TestProvisionRefusesUnsafeSessions checks the preconditions that are
// checked before anything is changed.
func TestProvisionRefusesUnsafeSessions(t *testing.T) {
	g := newFakeGuest(t)
	g.facts.Session.IsElevated = false
	if _, err := provision(t, g, nil); err == nil || !strings.Contains(err.Error(), "not elevated") {
		t.Errorf("non-elevated session: %v", err)
	}
	g = newFakeGuest(t)
	g.facts.OS.Is64BitProcess = false
	if _, err := provision(t, g, nil); err == nil {
		t.Error("32-bit PowerShell was accepted")
	}
	g = newFakeGuest(t)
	g.facts.OS.ProductType = facts.ProductTypeDomainController
	r, err := provision(t, g, nil)
	if err == nil || r.System.ProductName == "" {
		t.Errorf("domain controller: %v; the report must still describe the system", err)
	}
	if g.count("Apply") != 0 {
		t.Error("changes were applied to a refused system")
	}

	var p Provisioner
	if err := p.Prepare(map[string]any{"report_path": filepath.Join(t.TempDir(), "r.json")}); err != nil {
		t.Fatal(err)
	}
	if err := p.Provision(context.Background(), &packer.BasicUi{Writer: &bytes.Buffer{}, ErrorWriter: &bytes.Buffer{}}, newFakeGuest(t), map[string]any{"ConnType": "ssh"}); err == nil {
		t.Error("the SSH communicator was accepted")
	}
}

// TestProvisionUnknownRelease checks that a build missing from the release
// tables, newer or in between, is optimized with a warning.
func TestProvisionUnknownRelease(t *testing.T) {
	for _, build := range []int{18363, 26500} {
		g := newFakeGuest(t)
		g.facts.OS.Build = build
		r, err := provision(t, g, nil)
		if err != nil {
			t.Fatal(err)
		}
		if r.System.KnownRelease || r.Summary.Applied == 0 {
			t.Errorf("build %d: known %v, summary %+v", build, r.System.KnownRelease, r.Summary)
		}
		if len(r.Warnings) != 1 || !strings.Contains(r.Warnings[0], "not one of the releases") {
			t.Errorf("build %d: warnings %v", build, r.Warnings)
		}
	}
}

// TestReportDescribesRun checks the report fields that people and pipelines
// read.
func TestReportDescribesRun(t *testing.T) {
	g := newFakeGuest(t)
	r, err := provision(t, g, nil)
	if err != nil {
		t.Fatal(err)
	}
	if r.SchemaVersion != report.SchemaVersion || r.Profile != "recommended" || r.Mode != report.ModeApply {
		t.Errorf("header: %+v", r)
	}
	if r.System.Release != "Windows Server 2022" || r.System.Installation != "server_desktop" || r.System.ActivePower != balancedScheme {
		t.Errorf("system: %+v", r.System)
	}
	if !r.FinishedAt.After(r.StartedAt) && !r.FinishedAt.Equal(r.StartedAt) {
		t.Errorf("times: %s .. %s", r.StartedAt, r.FinishedAt)
	}
	for _, o := range r.Optimizations {
		if len(o.References) == 0 || len(o.Changes) == 0 || o.SelectedBy == "" {
			t.Errorf("%s: incomplete entry %+v", o.ID, o)
		}
		for _, c := range o.Changes {
			if o.Status == string(plan.StatusApplied) && (c.Before == "" || c.After == "") {
				t.Errorf("%s: applied change %s without before and after values", o.ID, c.ID)
			}
		}
	}
	lines := strings.Join(report.Build(report.Input{Mode: report.ModeApply, Reboot: report.Reboot{Required: true, Reason: "x"}, StartedAt: time.Now(), FinishedAt: time.Now()}).SummaryLines(), "\n")
	if !strings.Contains(lines, "reboot_if_required") {
		t.Errorf("the summary must say how to restart:\n%s", lines)
	}
}

// TestProvisionRollbackRetryRestarts checks that a rollback whose restart
// failed still restarts when it is run again, although the values already read
// as restored, and that a value this restart reverts stays in the journal.
func TestProvisionRollbackRetryRestarts(t *testing.T) {
	g := newFakeGuest(t)
	if _, err := provision(t, g, map[string]any{"profile": "custom", "include": []string{"storage.short_names_off"}}); err != nil {
		t.Fatal(err)
	}
	g.intercept = func(_ context.Context, command string) error {
		if strings.HasPrefix(command, "shutdown.exe") {
			return errors.New("access denied")
		}
		return nil
	}
	cfg := map[string]any{"rollback": true, "reboot_if_required": true}
	if _, err := provision(t, g, cfg); err == nil || len(g.journal) == 0 {
		t.Fatalf("error %v, journal %s", err, g.journal)
	}
	g.intercept = nil
	g.revertOnReboot[shortNamesValue] = catalog.Value{Present: true, Type: "DWord", Data: "1"}
	if _, err := provision(t, g, cfg); err == nil || g.bootTime != 1 || len(g.journal) == 0 {
		t.Fatalf("reverted by the restart: error %v, guest restarted %d times, journal %s", err, g.bootTime, g.journal)
	}
	clear(g.revertOnReboot)
	if _, err := provision(t, g, cfg); err != nil {
		t.Fatal(err)
	}
	if g.bootTime != 2 || len(g.journal) != 0 {
		t.Errorf("guest restarted %d times, journal %s", g.bootTime, g.journal)
	}
}

// TestProvisionUnknownWinRMWithNothingToRestore checks that a rollback leaves
// the journal alone when the WinRM configuration is unknown, also when every
// value already is the original one.
func TestProvisionUnknownWinRMWithNothingToRestore(t *testing.T) {
	g := newFakeGuest(t)
	if _, err := provision(t, g, map[string]any{"profile": "custom", "include": []string{"storage.short_names_off"}}); err != nil {
		t.Fatal(err)
	}
	journal := string(g.journal)
	clear(g.values)
	g.facts.WinRM = nil
	if _, err := provision(t, g, map[string]any{"rollback": true}); err == nil || !strings.Contains(err.Error(), "no changes were made") {
		t.Errorf("error %v", err)
	}
	if string(g.journal) != journal {
		t.Errorf("the journal changed to %s", g.journal)
	}
	r, err := provision(t, g, map[string]any{"rollback": true, "dry_run": true})
	if err != nil || !strings.Contains(strings.Join(r.Warnings, "\n"), "would stop") {
		t.Errorf("dry run: error %v, warnings %v", err, r.Warnings)
	}
}

func TestReportRecordsFailedRun(t *testing.T) {
	g := newFakeGuest(t)
	g.intercept = func(_ context.Context, command string) error {
		if strings.Contains(command, "-Action Apply") {
			return errors.New("connection reset")
		}
		return nil
	}
	r, err := provision(t, g, nil)
	if err == nil {
		t.Fatal("a lost connection must fail the build")
	}
	if r.Error != err.Error() || !strings.Contains(r.Error, "connection reset") {
		t.Errorf("report error %q, build error %q", r.Error, err)
	}
	if r.Summary.Pending == 0 || r.Journal.Added == 0 || r.Journal.Entries != r.Journal.Added {
		t.Errorf("summary %+v, journal %+v", r.Summary, r.Journal)
	}

	r, err = provision(t, newFakeGuest(t), nil)
	if err != nil || r.Error != "" {
		t.Errorf("successful run: error %v, report error %q", err, r.Error)
	}
}

func TestReportCountsOnlyWrittenJournalEntries(t *testing.T) {
	g := newFakeGuest(t)
	g.intercept = func(_ context.Context, command string) error {
		if strings.Contains(command, "-Action WriteJournal") {
			return errors.New("connection reset")
		}
		return nil
	}
	r, err := provision(t, g, nil)
	if err == nil || !strings.Contains(err.Error(), "no changes were made") {
		t.Fatalf("error %v", err)
	}
	if r.Journal.Added != 0 || r.Journal.Entries != 0 {
		t.Errorf("journal %+v, want nothing added", r.Journal)
	}
}

func TestGuestErrorReachesBuildError(t *testing.T) {
	g := newFakeGuest(t)
	g.journal = []byte("{}")
	g.failAction = map[string]string{"ReadJournal": "The journal directory is owned by S-1-5-32-545"}
	_, err := provision(t, g, nil)
	if err == nil || !strings.Contains(err.Error(), "owned by S-1-5-32-545") || strings.Contains(err.Error(), "ScriptBlock") {
		t.Errorf("error %v, want the guest's message without the stack trace", err)
	}
}

func TestProvisionRetryRestarts(t *testing.T) {
	g := newFakeGuest(t)
	g.intercept = func(_ context.Context, command string) error {
		if strings.HasPrefix(command, "shutdown.exe") {
			return errors.New("access denied")
		}
		return nil
	}
	cfg := map[string]any{"profile": "custom", "include": []string{"storage.short_names_off"}, "reboot_if_required": true}
	if _, err := provision(t, g, cfg); err == nil {
		t.Fatal("a failed restart must fail the build")
	}
	g.intercept = nil
	r, err := provision(t, g, cfg)
	if err != nil {
		t.Fatal(err)
	}
	if !r.Reboot.Performed || g.bootTime != 1 || g.count("Apply") != 1 {
		t.Errorf("retry: reboot %+v, guest restarted %d times, %d applies", r.Reboot, g.bootTime, g.count("Apply"))
	}
	r, err = provision(t, g, cfg)
	if err != nil {
		t.Fatal(err)
	}
	if r.Reboot.Required || g.bootTime != 1 {
		t.Errorf("after the restart: reboot %+v, guest restarted %d times", r.Reboot, g.bootTime)
	}
}

func TestProvisionRestartsWhenValueIsAppliedAgain(t *testing.T) {
	g := newFakeGuest(t)
	cfg := map[string]any{"profile": "custom", "include": []string{"storage.short_names_off"}}
	if _, err := provision(t, g, cfg); err != nil {
		t.Fatal(err)
	}
	g.reboot()
	clear(g.values)
	if _, err := provision(t, g, cfg); err != nil {
		t.Fatal(err)
	}
	cfg["reboot_if_required"] = true
	r, err := provision(t, g, cfg)
	if err != nil {
		t.Fatal(err)
	}
	if !r.Reboot.Performed || r.Journal.Entries != 1 {
		t.Errorf("reboot %+v, journal %+v", r.Reboot, r.Journal)
	}
}

const highPerformanceSleep = "power_setting:" + catalog.SchemeHighPerformance + "/" + catalog.SubgroupSleep + "/" + catalog.SettingStandbyIdle + "/ac"

func TestProvisionKeepsSchemeWithoutSleepProtection(t *testing.T) {
	g := newFakeGuest(t)
	g.failApply[highPerformanceSleep] = "access denied"
	r, err := provision(t, g, map[string]any{"profile": "performance", "categories": []string{"power"}})
	if err == nil {
		t.Fatal("a failed sleep setting must fail the build")
	}
	if g.facts.Power.ActiveScheme != balancedScheme {
		t.Errorf("activated %s although it can suspend the guest", g.facts.Power.ActiveScheme)
	}
	for _, id := range []string{"power.no_idle_sleep", "power.high_performance_scheme", "power.no_disk_idle"} {
		if o := optimization(t, r, id); o.Status != string(plan.StatusFailed) {
			t.Errorf("%s: %s", id, o.Status)
		}
	}
	if o := optimization(t, r, "power.hibernation_off"); o.Status != string(plan.StatusApplied) {
		t.Errorf("power.hibernation_off does not depend on the scheme: %s", o.Status)
	}
}

func TestProvisionKeepsSchemeWhenWinRMRegresses(t *testing.T) {
	g := newFakeGuest(t)
	g.breakWinRM = func(w *facts.WinRM) { w.Auth.Basic = false }
	r, err := provision(t, g, map[string]any{"profile": "performance", "fail_on_error": false})
	if err == nil || !strings.Contains(err.Error(), "WinRM configuration regressed") {
		t.Fatalf("error %v", err)
	}
	if g.count("Apply") != 1 || g.facts.Power.ActiveScheme != balancedScheme {
		t.Errorf("%d applies, active scheme %s", g.count("Apply"), g.facts.Power.ActiveScheme)
	}
	if r.Summary.Pending != 0 || r.Summary.Applied == 0 {
		t.Errorf("summary %+v, want the outcome of the first step", r.Summary)
	}
}

func TestProvisionFailsSettingsOfInactiveScheme(t *testing.T) {
	g := newFakeGuest(t)
	g.ignoreApply["power_scheme:active"] = true
	cfg := map[string]any{"profile": "performance", "categories": []string{"power"}}
	r, err := provision(t, g, cfg)
	if err == nil {
		t.Fatal("a scheme that was not activated must fail the build")
	}
	for _, id := range []string{"power.no_idle_sleep", "power.high_performance_scheme", "power.no_disk_idle"} {
		if o := optimization(t, r, id); o.Status != string(plan.StatusFailed) {
			t.Errorf("%s: %s", id, o.Status)
		}
	}
	clear(g.ignoreApply)
	if _, err := provision(t, g, cfg); err != nil || g.facts.Power.ActiveScheme != catalog.SchemeHighPerformance {
		t.Errorf("retry: error %v, active scheme %s", err, g.facts.Power.ActiveScheme)
	}
}

func TestUnusableJournalStopsRun(t *testing.T) {
	journals := map[string]string{
		"not JSON":       "{",
		"future version": `{"schema_version": 99, "entries": []}`,
	}
	for name, journal := range journals {
		for _, rollback := range []bool{false, true} {
			t.Run(fmt.Sprintf("%s, rollback %v", name, rollback), func(t *testing.T) {
				g := newFakeGuest(t)
				g.journal = []byte(journal)
				r, err := provision(t, g, map[string]any{"rollback": rollback})
				if err == nil || !strings.Contains(err.Error(), "rollback journal") {
					t.Fatalf("error %v", err)
				}
				if g.count("Apply") != 0 || string(g.journal) != journal || r.Error == "" {
					t.Errorf("%d applies, journal %s, report error %q", g.count("Apply"), g.journal, r.Error)
				}
			})
		}
	}
}

func TestRollbackAfterLostConnection(t *testing.T) {
	g := newFakeGuest(t)
	g.intercept = func(_ context.Context, command string) error {
		if strings.Contains(command, "-Action Inspect") && g.count("Apply") > 0 {
			return errors.New("connection reset")
		}
		return nil
	}
	if _, err := provision(t, g, map[string]any{"profile": "vdi"}); err == nil || g.count("Apply") == 0 {
		t.Fatalf("error %v after %d applies", err, g.count("Apply"))
	}
	g.intercept = nil
	j, err := plan.ParseJournal(g.journal)
	if err != nil || len(j.Entries) == 0 {
		t.Fatalf("journal %s: %v", g.journal, err)
	}
	if _, err := provision(t, g, map[string]any{"rollback": true}); err != nil {
		t.Fatal(err)
	}
	for _, e := range j.Entries {
		if got := g.value(e.Target); got != e.Original {
			t.Errorf("%s is %+v, want %+v", e.ID, got, e.Original)
		}
	}
	if len(g.journal) != 0 {
		t.Errorf("journal after rollback: %s", g.journal)
	}
}
