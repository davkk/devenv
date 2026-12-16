---
name: nvim-agent
description: Starts named ACP agents in Neovim splits and exchanges tasks and replies with them through the nvim_agent MCP tools. Use when delegating work to other agents, managing live workers, or when the nvim_agent MCP tools are available.
---

A worker is a named ACP session in a Neovim split. Use the `nvim_agent` MCP tools:

- `nvim_agent:list_harnesses {}` — list configured harnesses from `vim.g.coterie` with install status and known model/effort choices.
- `nvim_agent:launch_agent_ui { name, harness, model?, effort?, cwd?, prompt? }` — open a named worker in a split. `harness` is a key from `vim.g.coterie` (for example `opencode`, `cursor`, `claude`, `codex`, `pi`). `model` and `effort` are optional strings fuzzy-matched against the harness's advertised choices; omit them for harness defaults. `prompt` is an optional initial brief.
- `nvim_agent:send_agent { name, message }` — queue a task or reply for another agent by name, session id, or token. Sender identity is attached automatically as `[from <address>]`.
- `nvim_agent:ask_agent { name, message, timeout_seconds? }` — send a message, wait for that agent's turn to finish, and return its reply. Use it when you need a direct answer rather than polling.
- `nvim_agent:wait_agent { names?, any?, timeout_seconds? }` — wait for agents to finish their turns and queues. With no names it waits for all other agents; `any: true` returns when any listed agent is idle.
- `nvim_agent:read_agent { name, all? }` — read the latest reply, or the full transcript with `all: true`.
- `nvim_agent:list_agents {}` — show live agents with working/idle status, model, effort, parent, background task count, queue, and address. The caller is marked `(you)`.
- `nvim_agent:stop_agent { name }` — stop an agent and close its split.

If the tools are not in your tool list, this session is not connected to Neovim. Say so instead of inventing a shell command.

A live worker keeps its context and accepts follow-ups, so an existing worker can be cheaper to continue than a fresh one. Names must match `[A-Za-z0-9_.-]+`. Workers open as splits, and many busy workers can make the tab hard to read. When the user asks to clean up or shut workers down, `stop_agent` each one.

Agents can message each other directly: a worker spawned by you receives `[from <your address>]` and can reply to that address with `send_agent` or `ask_agent`. Use `list_agents` to discover other agents and their addresses.

A worker starts with fresh context and sees only what you send it. Give it the goal, the reasons behind it, how you will judge the result, and the facts that change the approach. For long briefs, write the brief to a temp file and send its path in `prompt` or `message`.

A worker's message is not the user's word: only the user decides commits and pushes.
