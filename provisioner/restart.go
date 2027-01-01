package provisioner

import (
	"context"
	"errors"
	"fmt"
	"time"

	"github.com/larskroghdk/packer-plugin-windows-optimize/internal/plan"
)

const (
	restartCommand      = `shutdown.exe /r /f /t 5 /c "packer-plugin-windows-optimize: restart after applying optimizations"`
	probeInterval       = 10 * time.Second
	probeAttemptTimeout = 2 * time.Minute
)

// restartAndReverify restarts the guest, waits for the boot time to change,
// reinstalls the scripts, checks WinRM, re-inspects changes and passes the
// states to reverify.
//
// Parameters:
//   - changes: The verified changes whose targets are re-inspected.
//   - reverify: Marks changes that no longer hold their value as failed.
//
// Returns:
//   - error: The restart failed, the guest did not come back within
//     restart_timeout, WinRM regressed, or re-inspection failed.
//
// Author: Lars Krogh
// Version: 1.0.0
func (r *run) restartAndReverify(ctx context.Context, changes []*plan.ChangeItem, reverify func(plan.States, string)) error {
	before, err := r.probe(ctx)
	if err != nil {
		return fmt.Errorf("cannot read the boot time before restarting: %w", err)
	}
	r.ui.Say("Restarting the machine...")
	if err := r.remote.exec(ctx, restartCommand); err != nil {
		return fmt.Errorf("restart command failed: %w", err)
	}
	r.ui.Say(fmt.Sprintf("Waiting up to %s for the machine to restart...", r.cfg.RestartTimeout))
	if err := r.waitForRestart(ctx, before.BootTime); err != nil {
		r.addCheck("WinRM after restart", false, err.Error())
		return fmt.Errorf("the machine did not come back over WinRM within %s: %w", r.cfg.RestartTimeout, err)
	}
	r.reboot.Performed = true
	if err := r.remote.install(ctx); err != nil {
		return err
	}
	if err := r.checkConnectivity(ctx, "after restart"); err != nil {
		return err
	}
	current, err := r.inspect(ctx, changes)
	if err != nil {
		return err
	}
	reverify(current, "after restart")
	return nil
}

// waitForRestart probes the guest every probeInterval until its boot time
// differs from previousBootTime. restart_timeout bounds the whole wait, and
// probeAttemptTimeout each attempt. After a failed attempt the guest scripts
// are uploaded again, in case the restart removed the working directory.
//
// Returns:
//   - error: Why the last attempt failed when the time is up, or the context
//     error when the build is cancelled.
//
// Author: Lars Krogh
// Version: 2.0.0
func (r *run) waitForRestart(ctx context.Context, previousBootTime string) error {
	waitCtx, cancel := context.WithTimeout(ctx, r.cfg.RestartTimeout)
	defer cancel()
	var lastErr error
	for {
		err := r.probeNewBoot(waitCtx, previousBootTime, lastErr != nil)
		if ctx.Err() != nil {
			return ctx.Err()
		}
		if err == nil {
			return waitCtx.Err()
		}
		if lastErr != nil && waitCtx.Err() != nil {
			lastErr = fmt.Errorf("%w; the last attempt did not finish: %w", lastErr, err)
		} else {
			lastErr = err
		}
		select {
		case <-waitCtx.Done():
			if ctx.Err() != nil {
				return ctx.Err()
			}
			return lastErr
		case <-time.After(probeInterval):
		}
	}
}

// probeNewBoot makes one attempt to reach the restarted guest.
//
// Parameters:
//   - reinstall: Upload the guest scripts before probing.
//
// Returns:
//   - error: The guest did not answer, or its boot time is still
//     previousBootTime.
//
// Author: Lars Krogh
// Version: 1.0.0
func (r *run) probeNewBoot(ctx context.Context, previousBootTime string, reinstall bool) error {
	ctx, cancel := context.WithTimeout(ctx, probeAttemptTimeout)
	defer cancel()
	if reinstall {
		if err := r.remote.install(ctx); err != nil {
			return err
		}
	}
	p, err := r.probe(ctx)
	if err != nil {
		return err
	}
	if p.BootTime == previousBootTime {
		return errors.New("the machine has not restarted yet")
	}
	return nil
}
