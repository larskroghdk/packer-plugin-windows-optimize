package provisioner

import (
	"context"
	"errors"
	"strings"
	"testing"
	"testing/synctest"
	"time"
)

// restartConfig selects one optimization that needs a restart.
//
// Author: Lars Krogh
// Version: 1.0.0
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
//
// Author: Lars Krogh
// Version: 1.0.0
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
//
// Author: Lars Krogh
// Version: 1.0.0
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
		if probes < 4 {
			t.Errorf("%d probes, want the old system, the lost connection, the new boot and the WinRM check", probes)
		}
	})
}

// TestRestartTimeout checks that restart_timeout bounds the wait, also when a
// probe never returns.
//
// Author: Lars Krogh
// Version: 1.0.0
func TestRestartTimeout(t *testing.T) {
	tests := map[string]struct {
		probe func(context.Context) error
		want  string
	}{
		"never restarts": {func(context.Context) error { return nil }, "has not restarted yet"},
		"probe hangs":    {func(ctx context.Context) error { <-ctx.Done(); return ctx.Err() }, "deadline exceeded"},
		"probe hangs after the shutdown": {func() func(context.Context) error {
			probes := 0
			return func(ctx context.Context) error {
				if probes++; probes == 1 {
					return nil
				}
				<-ctx.Done()
				return ctx.Err()
			}
		}(), "deadline exceeded"},
	}
	for name, tc := range tests {
		t.Run(name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				g := newFakeGuest(t)
				g.restartDelay = time.Hour
				g.intercept = afterRestart(tc.probe)
				start := time.Now()
				r, err := provision(t, g, restartConfig("1m"))
				if err == nil || !strings.Contains(err.Error(), tc.want) {
					t.Fatalf("error %v, want %q", err, tc.want)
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
//
// Author: Lars Krogh
// Version: 1.0.0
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
