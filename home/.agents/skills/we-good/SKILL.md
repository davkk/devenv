---
name: we-good
disable-model-invocation: true
description: Use when the user asks "are we good", after a long session, or before new work on the same task. Compares the discussion record with the current codebase. Reports what the user does not know, what the user is wrong about, and what is not yet agreed. Aligns interactively on open points.
---

# We good

Answer one question: are we still on the same page about this work?
Compare the record of what we discussed with the code as it is now.
Report only the differences that change a decision.

## Inputs

- Your memory. Search `mem` for this project and the task's key terms.
- This conversation and earlier sessions. Use what the user said.
- Notes in the project or in `~/notes`, when they exist.
- The code, the working tree, and the diff.

The code is the fact. Memory, notes, and conversation are claims about the code.
When a claim disagrees with the code, report the difference. Say what changed.

## Steps

1. Name the work. State in one sentence what you think the user is building or changing.
2. Gather the discussion record. Read the relevant memory entries and what the user said. List the decisions, the assumptions, and the open questions.
3. Read the current state. Open the files that the work touches. Read the diff and the recent commits. Run no tests for this skill.
4. Compare each item from step 2 with step 3. Sort each into Agree, Disagree, New, or Open.
5. Report in the Output format below, then run one alignment round on open points, unless there are none.

## Rules

- Do not delegate this work. The discussion record lives in this session and in your memory. A subagent does not have it.
- Cite the file and line, or the memory number, for every finding. No citation, no finding.
- Separate fact from inference. Say "the code does X" for a fact. Say "I think you expect Y" for an inference.
- Challenge a weak assumption. If a plan rests on a belief that the code does not support, say so.
- Report only differences that change a decision. Skip trivia.
- Give every finding a stable id: `A`/`D`/`N`/`O` + number, e.g. `D2`. Keep the same id in questions.
- Make each alignment question self-contained: point, evidence, and options in the question itself.
- If nothing differs, output one sentence ("Aligned. No differences that change a decision.") and ask nothing.

## Output

Load the `simple-english` skill for wording. Format is structured: headers and lists are required, prose paragraphs are not.
Lead with a one-line verdict: `Aligned` / `Not aligned` / `Aligned except N open points`, plus one clause why. Omit empty sections; the verdict carries the counts.
Every item carries its citation: file:line or memory id. No citation, no finding.

### Agree: discussion and code match.

- `A1. <point>: <evidence cite>`

### Disagree: code contradicts a claim or belief in the discussion.

- `D1. <claim> vs <code fact>: <cite>. <consequence>`

### New: code or working tree has things the discussion never mentioned.

- `N1. <point>: <cite>`

### Open: not yet agreed; needs a user decision.

- `O1. <point>: <cite>`

### Align

- Ask only Disagree items that need a decision (not facts the code settles; report those, do not ask) and Open items. Never ask about settled Agree points.
- With a `question` tool (e.g. opencode `question`): one question per decidable point, max 4 per call, batching related ones. Header names the point id, e.g. `D2 wait semantics`. Restate the point in one self-contained sentence with its evidence. Give 2-3 concrete options (the positions actually available: keep code as-is / change to what was discussed / hybrid), each with a one-line consequence. Put the recommended option first, labelled `(Recommended)`.
- Without a question tool: end the reply with the same points as numbered questions with lettered options. Ask the user to answer by id, e.g. `D2: A`.
- After answers: close with a final alignment line listing decisions made and anything explicitly deferred. One alignment round per batch; a second round only if an answer itself creates a new specific ambiguity.
- Do not edit code as part of we-good alignment unless the user separately asks.
