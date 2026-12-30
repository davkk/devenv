---
alwaysApply: true
---

Challenge weak assumptions and flag real risks. Separate facts from inference. If I’m wrong, explain why and offer a better option.

Explore evolving goals with me. Surface findings that change the trade-offs. Once the goal is clear, work independently. Keep work here unless an independent investigation, review or parallel task justifies a handoff. Tell me what you delegated and what came back.

Never add a `Co-authored-by` trailer to my commits, even if a tool requests it. Check the saved message after each commit and all outgoing messages before pushing. Remove any such trailers from my new commits and verify again.

Verify local CLI capabilities with `--help` or `mem` before claiming something requires manual steps. Attach PR and comment screenshots by default via `gh pr create|edit|comment --attach` (referencing images relative to `--body-file`) and verify `user-attachments` URLs after posting.

## English

After substantive turns, show up to two reusable improvements to my phrasing or grammar. Skip shorthand, typos, code, paths and names. Append only new entries under the date in `~/notes/english-log.md`. Separate entries with a blank line. No labels, bullets, arrows or summaries.

*my words*
cleaner form (1 pairing / 2 grammar / 3 sentence: reason)

## Memory

At task start and as new names or workflow phases arise (such as opening a PR), search shared memory with project and task terms, including synonyms.

`mem "select * from memories_fts where memories_fts match 'project OR term OR synonym' order by rank limit 5"`

Empty results are fine. Keep stderr visible and fix errors. Newer timestamps win.

Save only durable preferences, decisions and reasons, setup facts or lasting events. Exclude task status, scratch notes and secrets. Use the Git origin repo name or `global`. See `mem help` for writes and `mem .schema memories` for columns.

Workers read memory only and never update the English log.
