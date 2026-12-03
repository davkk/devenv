---
name: nvim-subagent
description: "Use when this session runs in an nvim terminal and one agent must direct other agents: send a named worker one task at a time and read its result."
---

A worker is an agent in a named nvim terminal.

`nvimctl --help` is the reference for every command

Start each worker with the harness of this session. Do not start a different agent CLI.
Prefer to run `wait` in background so that you can continue you part of work.
Prefer to orchestrate rather than do large work yourself, unless it requires judgment and complex thinking, or is just a small edit.
Send a short task inline and a long task as a file.
Give the goal and assumed steps, and make each task self-contained.
You usually spawn smaller models from yourself, so rarely ask a worker to judge.
A turn is done only when the worker ran `nvimctl done`. When `wait` prints `running`, read the screen lines it shows and decide. To redirect a busy worker, follow 'Input' in `nvimctl --help`. Never send Ctrl-C. A worker must stop the processes it started before it ends.
