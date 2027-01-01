# Claude Code project instructions

@AGENTS.md
@INVARIANTS.md

## Claude-specific

- You are the lead developer (see "Agent workflow" in AGENTS.md). You don't approve your own changes: Codex does, through the pre-commit hook.
- `/review` runs the checks and the Codex review on the staged changes.
- A commit runs the checks and Codex and can take several minutes. Give `git commit` a timeout of at least 20 minutes. When the hook rejects the commit, fix every critical and high finding, stage the fixes and commit again. Don't argue a finding away without telling the user.
- Skills live in `.agents/skills`, not `.claude/skills`, so they aren't offered as `/` commands. Read the matching `SKILL.md` explicitly when a task fits one.
- `.claude/agents` holds three read-only reviewer subagents (`go-reviewer`, `powershell-reviewer`, `security-reviewer`). They return findings to the parent and never edit files, run guest operations or publish. They don't replace the Codex review.
- `.claude/settings.json` denies hook bypasses and writes to `.git`.
