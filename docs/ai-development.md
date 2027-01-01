# AI-assisted development

Claude Code writes changes and Codex reviews every commit through a Git hook. The rules for agents are in [AGENTS.md](../AGENTS.md#agent-workflow). This page covers setup, the scripts, enforcement and troubleshooting.

**The hooks are optional for human contributors.** Nothing in the repository installs them for you, and a pull request needs only `make check` and CI. CI is authoritative.

```text
change ──▶ deterministic checks ──▶ Codex review (pre-commit) ──▶ commit ──▶ pre-push check ──▶ CI
```

## Setup

| Tool | Version tested | Install | Authenticate |
| --- | --- | --- | --- |
| PowerShell | 7.2 or later | `winget install Microsoft.PowerShell` | — |
| Codex CLI | 0.167.0 | See the [Codex CLI docs](https://developers.openai.com/codex/cli) | `codex login` |
| Pester | 5.6.1 or later | `Install-Module Pester -RequiredVersion 5.6.1 -Scope CurrentUser` | — |

Then, from the repository root:

```powershell
pwsh -NoProfile -File scripts/ai/Invoke-AgentWorkflow.ps1 -Stage InstallHooks
pwsh -NoProfile -File scripts/ai/Test-AgentEnvironment.ps1 -Live
```

`Test-AgentEnvironment.ps1` checks installation, versions, authentication and the hooks without printing credentials. `-Live` sends Codex one short prompt.

Never put a key in the repository, in `settings.psd1` or on a command line. The scripts pass prompts on standard input or in temporary files, and the usage log holds counts only.

## Scripts

All scripts are in `scripts/ai`, need PowerShell 7.2, and read their limits from [settings.psd1](../scripts/ai/settings.psd1).

| Script | Does |
| --- | --- |
| `Invoke-CodexReview.ps1 [-Commit <sha>] [-Force]` | Runs the matching checks and the Codex review on the staged changes or one commit, and stores the result |
| `Invoke-AgentWorkflow.ps1 -Stage PreCommit\|PrePush\|Status\|InstallHooks` | The hook entry points, the approval status of the staged changes, and hook installation |
| `Test-AgentEnvironment.ps1 [-Live]` | Readiness report |

In Claude Code, `/review` runs the first script.

### Codex review

The pre-commit hook identifies the staged changeset by two Git trees: the tree of `HEAD` and the tree of the index. It exports the index tree with `git archive` into a temporary directory, so unstaged edits and untracked files are neither checked nor reviewed. The checks, the review prompt and the schema are read from that snapshot too, and checks and agents run without Git's repository-local variables such as `GIT_INDEX_FILE`, which the hook inherits from Git. There it runs every check from `settings.psd1` whose path patterns match a changed file, stopping at the first failure. When all pass, it runs `codex exec --sandbox read-only --ephemeral` in the snapshot with [review-prompt.md](../scripts/ai/review-prompt.md), the diff on standard input and [review-schema.json](../scripts/ai/review-schema.json) as the required output format.

The changeset is approved only when the verdict is `approve` and no finding is critical or high. The policy is applied by the script, not taken from Codex, and `BlockingSeverities` in the settings can add severities but never remove those two. A non-zero exit code, a timeout, a missing CLI or an answer that does not match the schema blocks the commit; nothing approves by default. Each completed review is stored as `.git/ai/reviews/<base tree>-<result tree>.json`. A record approves only its own changeset, so any change to the staged content needs a new review, and committing the same content again does not.

Diffs over `MaxDiffBytes` are refused; split the commit.

### Pre-push

The pre-merge-commit hook runs the same gate for an automatic merge, and a merge that stops for conflicts goes through the pre-commit hook when it is committed. Either way the reviewed changeset is everything the merge brings into its first parent, conflict resolutions included.

The pre-push hook lists the outgoing commits and requires approving records that lead from each commit's first parent tree to its tree, for merge commits too. Usually that is the commit's own record. An amended commit is covered by the chain of the original commit's record and the amendment's record, which the pre-commit hook created; each of those reviews saw the complete resulting tree. The hook never starts a review. Commits made with `--no-verify`, and rebases that changed a commit's parent, need `Invoke-CodexReview.ps1 -Commit <sha>` before they can be pushed.

### Loops, retries and costs

- Every agent process gets `AI_AGENT_ACTIVE=1`. The scripts and hooks refuse to run when it is set, so an agent cannot start another agent or commit through the hooks.
- Each call has a timeout and at most `MaxAttempts` attempts. A timeout is not retried.
- `.git/ai/usage.jsonl` has one line per call with tokens, duration and outcome. Summarize it with:

  ```powershell
  Get-Content .git/ai/usage.jsonl | ConvertFrom-Json | Group-Object agent | Select-Object Name, Count
  ```

- Codex runs once per distinct staged changeset.

## Enforcement and its limits

Local hooks are a safety net. `git commit --no-verify`, another `core.hooksPath` or an edited review record bypasses them, and the records are not signed. `.claude/settings.json` denies these bypasses to Claude Code, but that only governs Claude.

The authoritative controls are on GitHub:

- `build.yml` runs `make check` on every push and pull request, including the agent workflow tests (`make test-ai`). CI does not trust local review records.
- Protect `main` so that changes arrive through pull requests with the `Lint, test and build` checks passing. This is a repository setting that needs an administrator. To create the ruleset:

  ```powershell
  gh api --method POST repos/larskroghdk/packer-plugin-windows-optimize/rulesets --input ruleset.json
  ```

  with `ruleset.json`:

  ```json
  {
    "name": "main",
    "target": "branch",
    "enforcement": "active",
    "conditions": { "ref_name": { "include": ["~DEFAULT_BRANCH"], "exclude": [] } },
    "rules": [
      { "type": "deletion" },
      { "type": "non_fast_forward" },
      { "type": "pull_request", "parameters": { "required_approving_review_count": 0, "dismiss_stale_reviews_on_push": true, "require_code_owner_review": false, "require_last_push_approval": false, "required_review_thread_resolution": true } },
      { "type": "required_status_checks", "parameters": { "strict_required_status_checks_policy": true, "required_status_checks": [
      { "context": "Lint, test and build" }
    ] } }
    ]
  }
  ```

- An independent Codex review in CI needs an OpenAI API key as a repository secret, because the local CLI uses a ChatGPT login. The repository has no such secret, so CI doesn't run one.

## Testing the workflow

`make test-ai` runs [test/ai/AgentWorkflow.Tests.ps1](../test/ai/AgentWorkflow.Tests.ps1). Each test builds a throwaway repository with a bare remote in Pester's TestDrive and puts [FakeAgent.ps1](../test/ai/FakeAgent.ps1) on PATH as `codex`. The tests make real commits and pushes and cover approval, rejection, a high finding with an approve verdict, Codex failure, malformed answers and wrong field types, timeouts, a missing CLI, failing checks, unstaged edits, staged settings that differ from the working tree, path-limited commits, an index that changes during the review, approval reuse and invalidation, nested agents, pushes with missing or rejected reviews, automatic merges, merges with unreviewed resolution edits, and the environment check. They make no network calls.

## Troubleshooting

| Symptom | Cause and fix |
| --- | --- |
| `pre-commit blocked: PowerShell 7 (pwsh) is required` | Install PowerShell 7 and make sure `pwsh` is on PATH for Git's shell. |
| `codex is not installed or not on PATH` | Install the Codex CLI, or set `Codex.Command` in `settings.psd1`. |
| `Codex exited with code 1: ... 401` | Run `codex login`. |
| `Codex timed out` | Large changesets take longer. Split the commit, or raise `Codex.TimeoutSeconds`. |
| `Check '<name>' failed` | Run the check locally (`make check`) and fix it. Checks run on the staged snapshot, so stage the fix. |
| `These commits have no approving Codex review` on push | Run `Invoke-CodexReview.ps1 -Commit <sha>` for each listed commit. |
| Hooks don't run on Linux or macOS | The hooks must be executable; they are stored with mode 100755. Check `ls -l .githooks`. |
| `started by an agent process` | An agent tried to commit or start another agent. Return the result to Claude and commit from there. |
