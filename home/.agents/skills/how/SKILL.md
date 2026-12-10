---
name: how
description: Use for "how does X work", code walkthroughs before changing something, and placement questions. Use it for ownership and layering questions. Explains subsystem architecture, runtime flow, and onboarding mental models. Use why for motivation.
---

# How

Answer "how does X work?" for a senior engineer who is new to the subsystem: enough to build a working mental model, not annotated source code. Do not change anything.

If the scope is ambiguous, state your reading and go; the user can redirect you.

Read the code yourself when the question fits one module or a narrow path. When it spans several subsystems or services, split it by the context each part needs and hand each part to a read-only worker through the nvim-subagent skill, so their file reads stay out of your context. Pick model and effort per part. Then write the explanation yourself from their findings.

The answer gives the mechanism and the runtime flow, the key concepts, where things live (paths), and the gotchas that would bite someone changing it. Size it to the question.
