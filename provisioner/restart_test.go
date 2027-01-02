package provisioner

import (
	"context"
	"errors"
	"io"
	"os"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"github.com/hashicorp/packer-plugin-sdk/packer"
	"github.com/larskroghdk/packer-plugin-windows-optimize/guest"
)

// restartConfig selects one optimization that needs a restart.
func restartConfig(timeout string) map[string]any {
	return map[string]any{
		"profile":            "custom",
		"include":            []string{"storage.short_names_off"},
		"reboot_if_required": true,
		"restart_timeout":    timeout,
	}
}

// afterRestart returns an intercept function that calls probe for every Probe
// action sent after the restart command.
func afterRestart(probe func(ctx context.Context) error) func(context.Context, string) error {
	restarted := false
	return func(ctx context.Context, command string) error {
		if strings.HasPrefix(command, "shutdown.exe") {
			restarted = true
		}
		if restarted && strings.Contains(command, "-Action Probe") {
			return probe(ctx)
		}
		return nil
	}
}

// TestRestartWaitsForNewBoot checks that lost connections and answers from the
// system that is still shutting down don't count as a restart.
func TestRestartWaitsForNewBoot(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		g := newFakeGuest(t)
		g.restartDelay = 25 * time.Second
		probes := 0
		g.intercept = afterRestart(func(context.Context) error {
			probes++
			if probes == 2 {
				return errors.New("connection refused")
			}
			return nil
		})
		r, err := provision(t, g, restartConfig("5m"))
		if err != nil {
			t.Fatal(err)
		}
		if !r.Reboot.Performed || g.bootTime != 1 {
			t.Errorf("reboot %+v, guest restarted %d times", r.Reboot, g.bootTime)
		}
		if probes != 4 || g.installs() != 1 {
			t.Errorf("%d probes, want the old system, the lost connection, the old system and the new boot; scripts installed %d times", probes, g.installs())
		}
	})
}

func TestRestartReinstallsMissingScripts(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		g := newFakeGuest(t)
		g.losesFiles = true
		r, err := provision(t, g, restartConfig("5m"))
		if err != nil {
			t.Fatal(err)
		}
		if !r.Reboot.Performed || g.installs() != 2 {
			t.Errorf("reboot %+v, scripts installed %d times", r.Reboot, g.installs())
		}
	})
}

// TestRestartTimeout checks that restart_timeout bounds the wait, also when a
// probe never returns.
func TestRestartTimeout(t *testing.T) {
	tests := map[string]struct {
		probe func(context.Context) error
		want  []string
	}{
		"never restarts": {func(context.Context) error { return nil }, []string{"has not restarted yet"}},
		"probe hangs":    {func(ctx context.Context) error { <-ctx.Done(); return ctx.Err() }, []string{"deadline exceeded"}},
		"probe hangs after the shutdown": {func() func(context.Context) error {
			probes := 0
			return func(ctx context.Context) error {
				if probes++; probes == 1 {
					return nil
				}
				<-ctx.Done()
				return ctx.Err()
			}
		}(), []string{"has not restarted yet", "deadline exceeded"}},
	}
	for name, tc := range tests {
		t.Run(name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				g := newFakeGuest(t)
				g.restartDelay = time.Hour
				g.intercept = afterRestart(tc.probe)
				start := time.Now()
				r, err := provision(t, g, restartConfig("1m"))
				for _, want := range tc.want {
					if err == nil || !strings.Contains(err.Error(), want) {
						t.Fatalf("error %v, want %q", err, want)
					}
				}
				if elapsed := time.Since(start); elapsed != time.Minute {
					t.Errorf("waited %s, want 1m0s", elapsed)
				}
				if r.Reboot.Performed {
					t.Error("the report says the restart was performed")
				}
			})
		})
	}
}

// TestRestartCancelled checks that cancelling the build ends the wait.
func TestRestartCancelled(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		g := newFakeGuest(t)
		g.restartDelay = time.Hour
		ctx, cancel := context.WithCancel(t.Context())
		g.intercept = afterRestart(func(context.Context) error { cancel(); return nil })
		if _, err := provisionContext(ctx, t, g, restartConfig("30m")); !errors.Is(err, context.Canceled) {
			t.Fatalf("error %v", err)
		}
	})
}

// hungTransfers is a guest whose file transfers block until release is closed
// and, like Packer's communicator, can't be cancelled.
type hungTransfers struct {
	*fakeGuest
	release chan struct{}
}

func (h hungTransfers) Upload(string, io.Reader, *os.FileInfo) error {
	<-h.release
	return nil
}

func (h hungTransfers) Download(string, io.Writer) error {
	<-h.release
	return nil
}

// TestHungGuestCallsEndWithContext checks that a deadline ends guest calls that
// don't observe it.
func TestHungGuestCallsEndWithContext(t *testing.T) {
	calls := map[string]func(context.Context, *remote) error{
		"command":  func(ctx context.Context, r *remote) error { return r.exec(ctx, "hang") },
		"upload":   func(ctx context.Context, r *remote) error { _, err := r.upload(ctx, "x.json", 1); return err },
		"download": func(ctx context.Context, r *remote) error { _, err := r.action(ctx, "Probe", nil); return err },
	}
	for name, call := range calls {
		t.Run(name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				release := make(chan struct{})
				defer close(release)
				g := newFakeGuest(t)
				g.intercept = func(_ context.Context, command string) error {
					if command == "hang" {
						<-release
					}
					return nil
				}
				ctx, cancel := context.WithTimeout(t.Context(), time.Minute)
				defer cancel()
				start := time.Now()
				r := newRemote(hungTransfers{g, release}, packer.TestUi(t), "test")
				g.files[r.path(guest.EntryScript)] = nil
				err := call(ctx, r)
				if !errors.Is(err, context.DeadlineExceeded) || time.Since(start) != time.Minute {
					t.Errorf("error %v after %s", err, time.Since(start))
				}
			})
		})
	}
}
