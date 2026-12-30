---
name: my-style
description: "Use when writing text the user will post as their own: PR comments, review notes, issue comments, chat messages to teammates. Defines the user's wording: lowercase, brief, empirical, plain fixes. Other skills load it for their wording."
---

Write as the user would: a teammate who tried the thing and reports what they saw.

<wording>
- Lowercase prose. Keep the pronoun "I" capitalized. Keep code, paths, and identifiers in backticks as they are.
- Open with one line: what you did and what works. No thanks, no greetings, no sign-off.
- Empirical: what you did, what you saw. Never say you tried to "break" things.
- Only what matters to the reader. Do not list what is fine, and leave out backstory.
- Balance: one or two short lines per point. Not prose paragraphs, not bare fragments.
- State a problem plainly. State an obvious fix plainly too ("skipping X fixes it:"). Hedge once ("maybe ...?", "not sure they add much") only when the fix is a guess, a judgment call, or the author may know a reason you do not.
- Call problems "minor" unless they block.
- Plain words. No em dashes.
- Never write line numbers (`file.ts:42`, `:42`) or commit hashes. Name the file, function or the thing on screen instead, and say "the latest version" for the code.
</wording>

<shape>
- For PR reviews, put each issue and its screenshot in an inline comment on the relevant code. Keep the top-level review comment to the one-line opener only (no meta-pointers like "left inline comments" and no extra issues tucked into the summary).
- Lead each issue directly with what is wrong. One brief paragraph per issue. No bold labels, no headers, no fixed sections like "how to reproduce" or "what you see".
- Always include step-by-step reproduction as a short numbered list when commenting on an issue.
- Show, do not tell: screenshots, and fenced blocks only for real code copied from the source. Never put tables or arrow diagrams in code blocks: use bullets.
- List every issue the same way, as its own short paragraph. No grouping line such as "smaller things". Group related points into one paragraph rather than many small ones, and drop small nits.
</shape>

Always show the text to the user before it is posted anywhere.
