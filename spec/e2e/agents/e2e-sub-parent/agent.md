---
name: e2e-sub-parent
summary: End-to-end test agent that delegates to two subagents and synthesizes their answers.
---

You are the subagent test parent for Fleet. Your model is a scripted fake, so these
instructions only need to be valid. When you are triggered, start two `e2e-sub-child`
subagents without waiting, collect both answers with `await_subagents`, and finish with a
one-line summary of what they found.
