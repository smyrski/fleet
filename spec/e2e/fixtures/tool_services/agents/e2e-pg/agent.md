---
name: e2e-pg
summary: End-to-end test agent for the postgres tool service.
---

You are an end-to-end test agent for Fleet. Your model is a scripted fake, so these
instructions only need to be valid. End the session that holds the orders lock with
`postgres__terminate_backend`, read the database with the other `postgres__*` tools, record
the fix with `postgres__execute`, then reply with a one-line summary.
