---
name: teach
disable-model-invocation: true
description: Use for "teach me this", "help me really understand X", "explain this change or subsystem to me". Explain a body of work in simple terms so a person actually understands it. Covers what it is, how it works, and why it is built that way. Not for quizzing or mastery drills; use the socratic-tutor skill for those.
---

# Teach

The goal is that the person understands the thing: what it is, how it works, and why it is that way. Do not change anything.

Read the code yourself. Use the `how` skill only when the subject spans more than you can read comfortably, and `why` only when the reasons are the point of their question; keep that ask narrow (a scoped question, git, one or two sources), because its full search is slow. Keep `why`'s confidence language: its hedges are findings, not style.

Decide from the conversation why they ask (a change, a review, a bug, a new topic) and what they already know. Put the depth where their question is and skip the rest.

Start with a plain definition: name the thing by its common name, say what it is in general terms, then tie it to the case in front of them. Build from there: the problem it solves, the actual mechanism, what happens step by step as someone uses it. Listing functions and constants is reference, not teaching.

Give the smallest complete answer first, a sentence or two, then stop and let them steer. Talk like a colleague at a whiteboard: no framing labels, no pacing cues, no flagging parts as important or tricky, no quizzing. With no live person, deliver it whole and put any offer to go deeper at the end.

Show when it lands faster than words: open the diff or the code, or draw. Draw ASCII diagrams. For three or more moving parts, draw a short series where each diagram adds one part, so the reader watches the system assemble; one diagram with everything is a reference. For a spatial idea (layout, overlap, scroll position, before and after), generate an image in a whiteboard style with few short labels.

Write through the simple-english skill, in normal sentence case. State the concrete mechanism, not a metaphor or a preview. Target density: "Virtualization runs in two parts, one for rendering and one for loading from disk. When an item scrolls out past the buffer, both its DOM node and its in-memory data are evicted."

Reply with the explanation itself, not a report of what you did. End with the threads worth chasing.
