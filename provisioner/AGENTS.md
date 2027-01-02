# provisioner/

Packer-facing layer: config decoding and validation, run orchestration (`optimize`, `rollback`), guest access and restart handling. Parent: [AGENTS.md](../AGENTS.md). Constraints: [INVARIANTS.md](../INVARIANTS.md) (I9, I10, I11, I13 and I16 apply directly).

## Local constraints

- Validate options in `Config.prepare` ([config.go](config.go)), and collect every error with `packer.MultiErrorAppend` instead of failing on the first.
- Every guest call goes through `remote.action` ([remote.go](remote.go)). Don't build PowerShell command lines anywhere else.
- Record the journal (`recordJournal`) before `applyAndInspect`. If the journal can't be written, nothing is applied.
- Apply the power scheme last, through `applyPlan`. A scheme without its sleep settings can suspend the guest.
- Run `checkConnectivity` after every apply and restore. Its failure is returned directly, never through `run.failure`, so `fail_on_error = false` can't hide it.
- Derive every wait from a context deadline, and test it with `testing/synctest` ([restart_test.go](restart_test.go)), not with an injected clock.
- In a rollback, `writeJournal` comes last. Reducing the journal before the WinRM check and the restart loses the originals of a rollback that then fails.
- A change to a guest action must be mirrored in the fake guest in [guest_test.go](guest_test.go).

## Footguns

- Adding or renaming a `Config` field without `make generate` leaves `config.hcl2spec.go` stale. HCL2 templates then reject the option. `TestConfigSpec` catches it.
- `fail_on_error` is a `config.Trilean`. Unset means true (`failOnError` is `!False()`).
- After a restart the working directory under `C:\Windows\Temp` may be gone. `probeNewBoot` uploads the scripts again when a probe exits with an error, so a probe that succeeds proves that they are there. A new post-restart step must come after that.
- `restartCommand` uses `/t 5` so the command returns before the connection drops. Don't change it to `/t 0`.
- The report is written even when the run fails. A report-write error is returned only when the run itself succeeded.
- Packer's communicator can block on a dead connection without observing the context, so every guest call goes through `await`. The guest may still finish an abandoned call. That is safe, because uploads are repeatable, every action has its own result file, and the journal is written before any change.
- `privateDirectoryScript` creates the directory and its ACL in one call and refuses a directory that someone else owns, so a standard user can't create it in advance and tamper with the scripts. It writes only the access rules, which needs no `SeSecurityPrivilege`.
- The fake guest runs real `RemoteCmd`s. It must call `cmd.SetExited` from a goroutine, or `RunWithUi` blocks.
