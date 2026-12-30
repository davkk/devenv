---
name: commit
description: use when user asks you to commit the current changes
---

Review the changes from the latest session. If the changes cover different aspects, split them into chunks. Commit each chunk separately. Keep the total number of commits low.

If earlier commits set a message convention, follow that convention. If the commits contain JIRA ticket codes, ask the caller to specify them explicitly.

Use a title only in most commits. Omit the body. Never add a `Co-authored-by` trailer. After each commit, run `git log -1 --format='%(trailers:key=Co-authored-by)'`. If it prints a trailer, amend the message to remove it and check again.
