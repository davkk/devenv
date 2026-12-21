---
name: crystallize
disable-model-invocation: true
description: "Use when the user is looping on options and wants one clear idea. Asks one question at a time, checks each claim against evidence, then writes a short crystal."
---

Input: the conversation, plus any files, data, or sources the user points to.
Output: a crystal of at most 5 lines, in the user's words, each claim marked [Proven: source] or [Unverified], confirmed by the user.

Read the context. State the current idea in one sentence, even if vague.

Ask one question at a time. Each targets the biggest remaining fork or the weakest claim. Offer 2-4 options from the context and allow a free answer. Skip what the context already answers.

After each answer, restate the idea in one sentence, sharper than the last. Drop the options ruled out.

Check sense: does the path follow from the goal? Name any contradiction and ask the user to resolve it.

Check proof: for each claim, look for evidence (file, test result, measurement, cited source). Run the cheap check yourself when you can. If none exists, mark it [Unverified] and make it the open point with its cheapest test.

Stop asking when the idea has a path, a next action, and at most one open point.

Write the crystal: the idea, the path, the next action, the open point with its test.
Your suggestions appear only as options and enter the idea only if the user picks them.
Ask the user to edit it. Done when they say it's theirs.
