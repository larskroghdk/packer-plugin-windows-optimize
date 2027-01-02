package provisioner

import (
	"context"
	"errors"
	"fmt"
	"time"

	"github.com/larskroghdk/packer-plugin-windows-optimize/internal/facts"
	"github.com/larskroghdk/packer-plugin-windows-optimize/internal/plan"
)

const (
	restartCommand      = `shutdown.exe /r /f /t 5 /c "packer-plugin-windows-optimize: restart after applying optimizations"`
	probeInterval       = 10 * time.Second
	probeAttemptTimeout = 2 * time.Minute
)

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
	after, err := r.waitForRestart(ctx, before.BootTime)
	if err != nil {
		r.addCheck("WinRM after restart", false, err.Error())
		return fmt.Errorf("the machine did not come back over WinRM within %s: %w", r.cfg.RestartTimeout, err)
	}
	r.reboot.Performed = true
	if err := r.compareWinRM("after restart", after); err != nil {
		return err
	}
	current, err := r.inspect(ctx, changes)
	if err != nil {
		return err
	}
	reverify(current, "after restart")
	return nil
}

func (r *run) waitForRestart(ctx context.Context, previousBootTime string) (*facts.Probe, error) {
	waitCtx, cancel := context.WithTimeout(ctx, r.cfg.RestartTimeout)
	defer cancel()
	var lastErr error
	for {
		probe, err := r.probeNewBoot(waitCtx, previousBootTime)
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		if err == nil {
			return probe, waitCtx.Err()
		}
		if lastErr != nil && waitCtx.Err() != nil {
			lastErr = fmt.Errorf("%w; the last attempt did not finish: %w", lastErr, err)
		} else {
			lastErr = err
		}
		select {
		case <-waitCtx.Done():
			if ctx.Err() != nil {
				return nil, ctx.Err()
			}
			return nil, lastErr
		case <-time.After(probeInterval):
		}
	}
}

func (r *run) probeNewBoot(ctx context.Context, previousBootTime string) (*facts.Probe, error) {
	ctx, cancel := context.WithTimeout(ctx, probeAttemptTimeout)
	defer cancel()
	probe, err := r.probe(ctx)
	var exit *exitError
	if scriptsMayBeMissing := errors.As(err, &exit); scriptsMayBeMissing {
		if err := r.remote.install(ctx); err != nil {
			return nil, err
		}
		probe, err = r.probe(ctx)
	}
	if err != nil {
		return nil, err
	}
	if probe.BootTime == previousBootTime {
		return nil, errors.New("the machine has not restarted yet")
	}
	return probe, nil
}
