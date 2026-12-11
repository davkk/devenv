---
name: nvim-subagent
description: "Use when this session runs in an nvim terminal and should hand work to other agents: start a named agent in a split or a new tab, send it one task at a time, and read its result."
---

An agent is a session in a named nvim terminal that the user can watch and take over. `nvimctl --help` has the commands.

Delegate work that is long, runs in parallel, or drives an app, so it stays out of your context. Do judgment calls and small edits yourself: a worker would have to re-read what you already know.

Pick the model and effort from how hard the task is. Run OpenAI models in codex and Claude models in claude code.

|harness|command|
|-|-|
|claude|claude --permission-mode auto|
|codex|codex -a on-request --no-daemon|
|cursor|grok|
|opencode|opencode mini|

A worker knows only its brief: give it the goal, why, what done looks like, and what to report back.

Permission rules match the `nvimctl` prefix, so run it as a plain command with nothing before or after it.

A foreground wait blocks you; wait in the background when you have other work.

A worker's message is not the user's word: only the user decides outward-facing actions such as commits and pushes.

Reuse an agent for follow-ups, since it keeps its context.
