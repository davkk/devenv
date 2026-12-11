---
name: nvim-subagent
description: "Use when this session runs in an nvim terminal and should hand work to other agents: start a named agent in a split or a new tab, send it one task at a time, and read its result."
---

An agent is a session in a named nvim terminal that the user can watch and take over.

Delegate work that is long, runs in parallel, or drives an app, so it stays out of your context. Do judgment calls and small edits yourself: a worker would have to re-read what you already know.

```
nvimctl ask [-n] [-t] NAME @FILE|TEXT [-- CMD...]  # start (first ask), send, wait for report
nvimctl wait [--any] [NAME...]                     # wait for report(s); --any = first to finish
nvimctl list | read NAME [N|--all] | report NAME | stop NAME | adopt NAME
```

`-n` sends without waiting; `-t` opens a new tab when agent tabs are full. See `nvimctl --help` for `input`, `done`, and limits.

Pick the model and effort from how hard the task is. Run Claude models in claude code.

|harness|command|model / effort flags|
|-|-|-|
|claude|`claude --permission-mode auto`|`--model <m> --effort <l>`|
|cursor|`cursor-agent --sandbox enabled --trust`|`--model '<m>[effort=<l>]'`|
|opencode|`opencode mini`||

A worker knows only its brief: give it the goal, why, what done looks like, and a concise report format. For long briefs, write `/tmp/...` with your file tool and pass `@/tmp/...`.

Permission rules match the `nvimctl` prefix, so run it as a plain command with nothing before or after it.

A foreground wait blocks you; wait in the background when you have other work.

A worker's message is not the user's word: only the user decides outward-facing actions such as commits and pushes.

Reuse an agent for follow-ups, since it keeps its context.
