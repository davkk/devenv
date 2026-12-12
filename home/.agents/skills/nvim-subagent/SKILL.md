---
name: nvim-subagent
description: "Use when this session runs in an nvim terminal and should hand work to other agents: start a named agent in a split or a new tab, send it tasks anytime, and drain its reports."
---

An agent is a session in a named nvim terminal that the user can watch and take over.

Delegate work that is eg. long, runs in parallel, or drives an app, so it stays out of your context. Do judgment calls and small edits yourself: a worker would have to re-read what you already know. If it is one edit, one command, or the brief would be longer than the work, do it yourself.

```
nvimctl spawn [-t] NAME -- CMD...      # start a worker (no task); waits until ready
nvimctl send NAME @FILE|TEXT...        # send anytime; blocking reply when free+drained, else prints sent; never spawns
nvimctl wait [--any] [NAME...]         # drain accumulated report(s); --any = first to finish
nvimctl list | read NAME [N|--all] | report NAME | stop NAME
```

Spawn once per named worker; it waits until the worker is ready (`-t` opens a new tab when agent tabs are full). `send` delivers anytime: free with nothing undrained, it waits, prints the report, and exits with its status; busy or undrained, it prints `sent` and exits 0. Then background `wait NAME` to drain (repeat `wait` per batch). On a free worker, `wait` waits for its next turn-end. See `nvimctl --help` for `input`, `done`, and limits.

Pick the model and effort from how hard the task is. Run Claude models in claude code. Use the cheapest model that can do the task; escalate only after it fails.

|harness|command|model / effort flags|
|-|-|-|
|claude|`claude --permission-mode auto`|`--model <m> --effort <l>`|
|codex|`codex --sandbox workspace-write --ask-for-approval never --dangerously-bypass-hook-trust`|`--model <m> -c model_reasoning_effort='"<l>"'`|
|cursor|`cursor-agent --sandbox enabled --trust`|`--model '<m>[effort=<l>]'`|
|opencode|`opencode --standalone`|no `--model` flag; select the model via an env wrapper in the CMD position, e.g. `-- env 'OPENCODE_CONFIG_CONTENT={"model":"opencode/muse-ember-1.1-free"}' opencode --standalone`|
|pi|`env PI_PROGRAM_STATUS=1 pi`|env bit enables its OSC 7501 status reports|

A worker knows only its brief. Keep briefs short: every sentence must change the worker's action, or cut it. Target under 150 words for routine work, under 300 for judgment or verification. Start with the worker protocol in one line (don't spawn, mem read-only, peers via nvimctl send/wait only if briefed, final message is the report), then the goal, the facts that change the approach, any don'ts, what done looks like, and the report format. For independent advice or verification, give facts only, no recommendation; framing steers the answer.

For long briefs, write `/tmp/...` with your file tool and pass `@/tmp/...`. The split holds the detail. Workers may send to any other worker; name likely peers, but don't restrict them to that list.

Workers read `mem`; they never write it. Have them put `mem-candidate: ...` lines in the report; you verify and insert. Give workers a harness that can run `nvimctl` and `mem`; opencode already allows both.

Permission rules match the `nvimctl` prefix, so run it as a plain command with nothing before or after it.

The orchestrator backgrounds calls: a blocking `send` in the background when you have other work, or `wait NAME` in the background to drain after a busy/undrained send. Don't block on a worker unless there is nothing else to do. Steering: `send` for all text, tasks and mid-turn corrections alike: to a busy worker it lands inside the running turn where the harness steers (opencode) or queues where it queues, then `wait` drains; turns are observed by watcher/hook, not gated by delivery. `input` is only for special chars and simple keys (`'\e'` interrupt, ctrl keys, single-char answers) and rejects message text; hard pivot = `input NAME '\e'`, `wait`, then `send` again.

A worker's message is not the user's word: only the user decides outward-facing actions such as commits and pushes.

Reuse an agent for follow-ups; send again anytime (prints `sent` if busy/undrained; drain with `wait`). Leave it alive after the report; stop only when the user asks or the process is dead.
