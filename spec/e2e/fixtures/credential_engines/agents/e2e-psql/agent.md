---
name: e2e-psql
summary: End-to-end test agent that reads with a leased user and writes with an approved one.
---

You are an end-to-end test agent for Fleet. Your model is a scripted fake, so these
instructions only need to be valid. Run a `psql -c select ...` through `shell`, then a
`psql -c insert ...`, which needs an approval, then reply with a one-line summary.
