---
name: nvim-subagent
description: "Use when this session runs in an nvim terminal and one agent must direct other agents: send a named worker one task at a time and read its result."
---

# Nvim subagents

A worker is an agent in a named nvim terminal. `nvimctl --help` is the reference for every command, and `nvimctl list` shows the workers.

Start each worker with the harness of this session: pass it as `-- CMD` on the first `ask`. Do not start a different agent CLI.

Send a short task inline and a long task as a file. Give the goal and exact steps, and make each task self-contained. Make all decisions yourself. Never ask a worker to judge, review, choose, or rank.
