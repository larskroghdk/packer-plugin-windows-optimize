# AI-assisted development

Claude Code writes changes and Codex reviews every commit through a Git hook. The rules for agents are in [AGENTS.md](../AGENTS.md#agent-workflow).

**The hooks are optional for human contributors.** Nothing installs them for you, and a pull request needs only `make check` and CI.

## Setup

1. Install PowerShell 7.4 or later and the [Codex CLI](https://developers.openai.com/codex/cli), and run `codex login`.
2. Run `git config core.hooksPath .githooks` in the repository.

## What happens on a commit

The pre-commit and pre-merge-commit hooks run [Invoke-CodexReview.ps1](../scripts/ai/Invoke-CodexReview.ps1):

1. It exports the staged content to a temporary directory. Unstaged edits are neither checked nor reviewed.
2. It runs [scripts/check.sh](../scripts/check.sh) there, the same list of checks that `make check` and CI run.
3. Codex reviews the diff in a read-only sandbox, with [review-prompt.md](../scripts/ai/review-prompt.md) as its instructions.
4. The commit is blocked by a critical or high finding, a failed check, a timeout, a missing CLI or an invalid answer.

The result is stored in `.git/ai/reviews` under the base tree and the staged tree, so an approval is valid for exactly that content. Committing the same content again doesn't start a new review.

In Claude Code, `/review` runs the same script without committing. Add `-Force` to review approved content again.

## Limits

Local hooks are a safety net, not a security boundary: `--no-verify` or an edited record bypasses them. `.claude/settings.json` denies the bypasses to Claude Code. The authoritative controls are the pull request rule and the required `Lint, test and build` check on `main`.

The checks run code from the change. Let CI run first on a contributor's pull request before you commit or review it locally.

## Instruction files

Each rule has one home. Link to it instead of copying it into a skill or a tool-specific file.

| File | Holds | Read by |
| --- | --- | --- |
| `AGENTS.md`, also in subfolders | How to work here | Codex directly, Claude Code through `CLAUDE.md`, Copilot through a link |
| `INVARIANTS.md` | Hard constraints | Everyone, through `AGENTS.md` or `CLAUDE.md` |
| `.agents/skills` | Procedures for single tasks | Codex as skills, others as files |
| `CLAUDE.md`, `.claude` | Claude Code notes, `/review`, a reviewer subagent, denied commands | Claude Code |
| `.github/copilot-instructions.md`, `.github/instructions` | A link to `AGENTS.md`, workflow rules | GitHub Copilot |

## Changing the gate

`make test-ai` tests the gate with real commits in a throwaway repository and a fake Codex. The hook and CI run these tests only when the tooling changes.

## Troubleshooting

| Message | Cause and fix |
| --- | --- |
| `pwsh: not found` | Install PowerShell 7 and make sure Git's shell finds `pwsh`. |
| `codex is not installed or not on PATH` | Install the Codex CLI. |
| `Codex exited with code 1` with a 401 error | Run `codex login`. |
| `a check failed` | Fix the reported problem and stage the fix. |
| `timed out`, or `the diff is larger than <limit> bytes` | Split the commit. |
| `an agent process started this script` | An agent tried to commit. Return the result to Claude and commit from there. |
