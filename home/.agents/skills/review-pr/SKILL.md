---
name: review-pr
description: "Use when the user asks to review a teammate's GitHub PR, for example \"review PR #N\" or \"review X's PR\". Reads the diff, drives the real app with an agent, reports in chat, and drafts the PR comment. Also use to re-check a PR after fixes land."
---

Review the PR the way the user does. Report first, comment second. Never post, approve, or edit a comment without the user's go-ahead.

## Find

1. Run `gh pr list`, then `gh pr view N` for the body, files, and base.
2. Read the verification steps in the PR body. They are the test plan.
3. Read every existing review, inline comment and author reply (`gh api .../issues/N/comments`, `.../pulls/N/reviews`, `.../pulls/N/comments`). Never repeat a point another reviewer already made, or one the author already acknowledged (for example "still pending"). Raise it again only with new facts, as a reply in that thread. If the PR changed since your last review, re-review the new head before drafting.

## Check out

1. Check out the PR branch in the current review worktree: `git switch` to a tracking branch. Do not create extra worktrees.
2. If dependencies changed, run the repo's install.

## Read

Read each change in the context of the whole app, not only the +/- lines. Open the surrounding files and the code that calls or is called by the change. Look for duplication with existing features, drift between two sources of the same thing, and behavior the change alters elsewhere.

Skim the whole diff and be critical of code smells. Read the security-sensitive parts (auth, process boundaries, network, file access) with care. Note real issues only. Sources:

1. Comments: read `no-comments` skill. Apply its criteria to the comments the PR adds. Do not edit anything.
2. Tooling: run the repo's own lint, format check, and type check on the changed files only Use the tools the repo configures. Never add or run new tools. Report only errors the PR introduces. If unsure, compare with the base branch.
3. Smells you see: dead code, duplication, tests that match source text instead of behavior, over-long functions.
4. Tests: review every added or changed test. Surface tests that are unnecessary or excessive: duplicate coverage, tests of trivial code or copy text, assertions on implementation details or source text, oversized fixtures, many near-identical cases.

If the UI follows an agreed design (mock-up, design spec), do not comment on its styling. Put the weight on the tests: redundant tests, the same case tested at several levels, and asserts that check markup or source text.

Each finding goes into the comment. Anchor inline comments to the line, but never write line numbers in the text.

## Drive

Drive the real app to see the change live. How to launch, drive, capture evidence, and clean up comes from the repo's verification skill (`verify-*` in its skills folder). If the repo has none, tell the user and ask: create one first with the `create-verification-skill` skill, or drive ad hoc this time following the same steps that skill describes.

Delegate the drive with the `nvim-subagent` skill to a cheap agent (go higher if it misreads screens). Its brief points at the verification skill and adds what is specific to this review:
- The PR's steps, then edge cases.
- A screenshot after every step in `shots/`, with the visual oddities in each. Shoot new screens in both themes if the app has them.
- `report.md` at the end, and everything it started stopped.

If steps fail with network errors (unreachable host, DNS), tell the user and rerun only those steps once the network is back. Do not report them as bugs.

## Verify

Do not trust the agent. Open the key screenshots and read the code before you call anything a bug.

Flag only what the PR changes. Before you keep a finding, run the same steps or read the same code on the base branch: if it behaves the same there, drop it. Also drop harness artifacts and behavior that is by design (check the PR's spec, the ticket, and the docs the change points to). Tell the user about the dropped ones in chat. Never put them in the PR comment.

## Report

Report to the user in chat first, in this order: what works, what is for the author to decide, code notes, not checked. End with a recommendation: approve or not.

## Comment

Draft the review and show it as readable text: the top-level body, then each inline comment under the file and the thing it points at. Keep the files next to each other: `review.json` for an inline review, `comment.md` for a top-level comment with screenshots.

Load `my-style` and follow it for all wording and shape. On top of it, for a PR:
- Flag only what this PR changes (see Verify).
- Give reproduction steps from a fresh start, including setup such as first-run dialogs.
- Before posting, `git fetch` and make sure that the PR head is still the commit you reviewed (`commit_id` in review.json). If it moved, re-review first.
- Not granular. Group related findings into one comment (one per screen, one for the tests), few enough that the author reads them all (about 3 to 5 inline comments). Drop small nits such as single comments to delete.
- Inline comments go in one review: `gh api repos/O/R/pulls/N/reviews --input review.json` with `commit_id`, `event: COMMENT`, and `comments` anchored to added lines (check each anchor in the diff first).

Screenshots: put `comment.md` next to the images and reference them relative to its folder (`./shots/x.png`). Images upload only through `gh pr comment --attach`, at the moment of posting. `gh` has no draft upload, and `gh pr review` has no `--attach`. When you show the draft, say that the image links are still local paths, and show the exact post command with each `--attach` path matching its reference. Do not post to a scratch issue unless the user asks.

After the user approves:
1. `gh pr comment N --body-file comment.md --attach <each image>`
2. Read the body back with `gh api`. Every image link must be `github.com/user-attachments`.

To revise: `gh pr comment N --edit-last`, same rules.
To approve: `gh pr review N --approve --body "<user's words>"`.

## Recheck

When fixes land: `git fetch`, fast-forward, read the fix diff, have an agent re-run the exact repro steps, then report.

## Clean up

Stop the app and the agents you started. Free the port. Delete throwaway data dirs. Keep `shots/` and `comment.md` until the comment is posted.
