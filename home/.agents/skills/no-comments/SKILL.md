---
name: no-comments
disable-model-invocation: true
description: Use when you want comments cleaned up. Delete every comment that states no fact the code doesn't already tell you. Put only comments citing unchecked facts on a quickfix list. Flag code that needs reshaping instead of prose.
---

# No comments

Delete every comment that carries no information the code doesn't already tell you. A comment stating a fact that cannot be deduced from the code might be helpful; everything else goes, including accurate comments and comments you merely find defensible. Send a comment to the quickfix list only when you cannot check its factual basis; a doubtful comment is never yours to delete.

## Scope

If the caller names files or a diff, use them. Otherwise, use the working tree diff against the base branch. The default base branch is `main`.

## Delete

Delete these comments:

- Narration that restates the line below, the block below, or what the surrounding code represents, does, or is for. Accuracy is not information.
- Section banners, block summaries, and commented-out code.
- Workaround sermons that explain why a workaround exists. If the workaround is in our own code, delete the comment and flag the symbol.
- `IMPORTANT`, `do not remove`, `too risky`, `fine for now`, and long justifications. If you trace and refute the claim, delete the comment. If the claim concerns our own code, delete the comment.
- Any comment that the code beside it contradicts.
- Suppressions whose rule catches real bugs or protects correctness or safety. Delete the suppression. Flag the symbol that it protected.

Do not shorten a comment to save it.

## Keep

A comment survives only by stating a fact that cannot be deduced from the code, nearby code, names, types, and callers included. Keep:

- Legal or license headers.
- Facts not deducible from the code: behavior an external dependency, platform, vendor, or protocol forces (we cannot reshape it), magic values and wire formats, lifecycle guarantees such as staleness or replacement.
- `// prettier-ignore`.
- Lint suppressions whose rule is faulty, pedantic, or style only.
- Doc comments that define a public API contract, only the contract facts a caller cannot deduce from the signature and types.
- Issue or RFC links that explain a constraint that code cannot express.

A keep needs proof, not a claim. Read the nearby code. Trace the named symbol or call. If the history matters, run the `why` skill. Without proof of a non-deducible fact, delete. Do not downgrade to doubt.

## Doubt

Narrow: use it only when you cannot check whether the comment states a non-deducible fact: it cites external history, a ticket, or behavior in code outside the scope you can read. Useless-but-plausible, accurate-but-deducible, and "might help a reader" comments are deletions, not doubts.

Leave the comment in place and report it, naming the unchecked fact.

Severity:

- `warning`: delete the comment if the caller agrees.
- `note`: keep the comment. You cannot prove the exception.

## Review list

Follow the `qf` skill. Produce a quickfix list with one line per doubtful comment. Give the reason. State what settles the doubt.

## Fix

If you have a confident verdict, act. If the comment concerns our own code, make the smallest change in scope that removes the reason for the comment. Delete the dead path. Drop the unused parameter. Rename the symbol. Add the type. Call the real API. Do not add guards that only hide the symptom.

If the root cause sits outside the scope, land the smallest in-scope fix. Leave the rest open.

## Report

Name the files that you touched. Give the deletion count. Give the review list size. Name the comments that you kept and the exception that saved each one. Name the fixes. State what stays open.
