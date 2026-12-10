---
name: why
description: Use for "why does X work this way", "why we picked Y", design rationale, regressions, postmortems, or data-backed thresholds. Searches the evidence sources (tags file, source control, long-form docs, error tracking) and returns a cited read on decisions and tradeoffs. Use how for runtime behavior.
---

# Why

Find the forces that shaped a piece of code: decisions, tradeoffs, edge cases, external constraints. `how` covers what the code does. Do not change anything.

Stay inside the repository that owns the target. Other repos of the user are not evidence about this one; if a comparison would really help, ask first.

## Target

If the target is vague, take your best guess from the conversation (open files, recent edits, last topic), state it in a few words, and proceed. The user can redirect you.

## Evidence

Start with the code anchor yourself: file paths and line ranges, key symbols, and the commits that touched them (`git blame -L`, `git log --follow -p`, `git log --oneline -20`). Often this answers the question; then stop.

The sources, roughly cheapest first:

- Source control: commit messages, PRs and their review threads (`gh pr view`, `gh api`), linked tickets.
- Tags file and code comments near the target.
- Long-form docs: specs, ADRs, READMEs, `docs/`, notes the repo points to.
- Error tracking and incidents, when the code looks like a fix.

Search the ones the question needs. When several need deep reading, hand each to a read-only worker through the nvim-subagent skill and give each the anchor, so you keep only their findings. Workers do not write anything. Record a source you skipped and why, so a null result is not mistaken for a search.

Do not treat the latest commit as the reason; the current shape often comes from several earlier decisions.

## Answer

Keep what the evidence shows apart from what you infer, and say how confident you are in each inference. Give competing explanations when the evidence does not settle it, and say what is still unknown. Cite every finding (commit, PR, file and line, doc). List the sources you checked, one line each, including the empty and skipped ones.

Match the size to the question. A one-commit answer is a few lines.

If the user asks before changing this code, end with the constraints the history sets: what to preserve, what can change, what to avoid, and the risks.
