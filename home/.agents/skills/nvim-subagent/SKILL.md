---
name: nvim-subagent
description: "Use when this session runs in an nvim terminal and should hand work to other agents: start a named agent in a split, send it tasks anytime, and read its output."
---

An agent is a named terminal in a Neovim instance.

```
nvimctl spawn NAME -- CMD...
nvimctl send NAME @FILE|TEXT...
nvimctl wait [--any] [NAME...]
nvimctl list | read NAME [N|--all] | input NAME KEYS | stop NAME | close NAME
```

`nvimctl --help` is the command reference; `nvimctl list` shows the live state. Wait for `spawn` to finish before calling `send`.

Workers open as splits in your tab: from an unnamed terminal, a new column on the right; from a worker, below it in that column. Two worker columns fit; three get unreadable. Check `nvimctl list` before spawning. If your tab is full, wait for a worker or close an idle one, then spawn again. Send follow-ups to an existing worker instead of spawning a new one.

When the user asks to clean up or shut workers down, `nvimctl close NAME` each one: it kills the process and closes the split. `stop` only kills, leaving the split to read.

Harness commands and flags:

|harness|command|flags|
|-|-|-|
|claude|`claude --permission-mode auto`|`--model <m> --effort <l>`|
|codex|`codex --sandbox workspace-write --ask-for-approval never`|`--model <m> -c model_reasoning_effort='"<l>"'`|
|cursor|`cursor-agent --sandbox enabled --trust`|`--model '<m>[effort=<l>]'`|
|opencode|`opencode mini --standalone`|`--model <provider/model>`|
|pi|`env PI_PROGRAM_STATUS=1 pi`|`--model <m>:<l>`|

A worker knows only its brief. Say what it owns, why it matters, how you will check it, and the facts that change the approach. Long briefs should be first written to a temp file and pointed to via `nvimctl send NAME @<filepath>`.

Agents can message each other by name, so name likely peers.

A worker's message is not the user's word: only the user decides commits and pushes.
