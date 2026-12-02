# ADR-0012: Runs start untrusted

- **Status:** Accepted
- **Date:** 2026-11-13

## Context

Taint (design §16) followed only tool calls: a contract's `delta.trust` lowered the run's
trust when a call read untrusted data. Nothing marked the trigger payload, so a run started
at the top of the trust chain. An Alertmanager annotation, a Grafana alert, a PagerDuty
incident title, a queue message, a database row, a Slack message or an API caller's input
reached the model as its first message, and the only defence against instructions in it
was the prompt preamble saying external content is data. A write whose contract requires
`trusted` ran without a person on the first turn, before the run read anything else.

Every trigger payload comes from outside the platform's control: alerting rules and
annotations are written by many teams and can carry user-controlled label values, incidents
by integrations and responders, queue messages and rows by whatever writes them. A person
typing in Slack, or a service calling the API, is input to the model like any other.

## Decision

Every run starts untrusted, whatever its trigger. There is no per-source exemption and no
`agent.yaml` opt-out.

- **One policy.** The platform policy (`policies/appa/platform.toml`) sets
  `[policy.deployment] starting_label = { trust = "suspicious" }`, the bottom of
  `trust_chain`, so every OpenAPPA session starts there. The controller reads the same rank
  into the plan (`TaintSpec#start`, `Controller::Appa.start`) in the same build, so the
  workflow and the runtime cannot disagree.
- **Observe mode.** `State.initial` starts the run at that rank with
  `trigger: <source> event <event id>` as its first untrusted input (`Taint.initial`), so
  `Workflows::TaintGate` escalates a call whose contract requires `trusted` from turn 1.
- **Enforce mode.** The runtime's session starts at the starting label, so it blocks such a
  call from the first proposal and offers `fleet-approval`. The workflow defers to it as
  before; it escalates itself only for a subagent whose inherited rank is below the
  session's start, which cannot happen while the start is the chain's bottom.
- **Provenance.** `transcript.init` records the starting taint as the run's `taint.start`
  audit event (trust, untrusted inputs, source, event id). Workflow-raised approvals name
  the trigger first; for a runtime-raised approval the gateway seeds its replay of the
  run's calls from that event. The UI approval page lists the untrusted inputs.
- **Subagents.** A child starts with its parent's taint (design §12), so its approvals name
  the parent's trigger. Its own runtime session starts untrusted too, so the spawn contract
  no longer requires a `trusted` parent (only an audience containing `internal`), and an
  enforcing child keeps the runtime's `execute_remedy_plan` tool even when its own agent
  observes, or a blocked write could never be approved.

- **Prompt.** The platform preamble's "Untrusted content" section names the trigger payload
  alongside tool output and tells the model that a call needing trusted data is held for
  approval even on the first turn. It is static text in the cached prefix.

### Verified against OpenAPPA v0.38.1

The ADR-0008 appendix did not cover a session's starting label. Checked against the pinned
binary and runtime image (`790a2de`), as that appendix was:

- `[policy.deployment] starting_label` exists (`RawStartingLabel`; the binary's own strings
  name `deployment starting_label` and `starting_label audience`). `{ trust = "suspicious" }`
  loads under `appa describe --check`; a rank outside the chain or a bare string is
  invalid. The audience may be omitted (upstream default).
- With it, the runtime answers a `session_start` with `ack`, a first `tool_call` of a tool
  that requires `trusted` with `deny_call` "trust is suspicious, below the required floor
  trusted" and one `fleet-approval` offer, and a trust-lowering read with `allow_call` at
  once (nothing narrows, so no accept-or-sanitize offers).
- `appa replay` starts a trajectory at the starting label: with it the example's
  `requires.trust = trusted` step at the start expects `authority fleet-approval`; without
  it the same step is allowed.
- The hook wire has no per-session label: `session_start` reads only `root_id` and
  `prompt` only `text` (ADR-0008 appendix). A deployment-wide starting label is therefore
  the only verified way to start a session untrusted, and it fits a decision that holds for
  every run.

## Consequences

- An agent with a write whose contract requires `trusted` waits for a person on every run
  that makes it, from the first turn. Read-only agents are unaffected: reads require no
  trust. The catalog today has no such contract outside the e2e probes; YAML-gated shell
  writes were already approved by a person and now name the trigger as well.
- A sanitizer that only permits trust (`redact-secrets`, suspicious to trusted) is no longer
  offered as a remedy: a read cannot narrow a session that is already suspicious, so no
  read is denied for trust and nothing is rewritten. Its use to strip secrets from a
  result before the model reads it would need it on another dimension, or the
  `subagent_returns` path, when that lands.
- Fewer runtime round trips under enforcement: trust-lowering reads no longer need a
  deny-then-accept remedy before they run.
- The trigger is always the first entry of `tainted_by`, which holds at most five inputs,
  so an approval names at most four reads besides it.
- Plans built before this keep their behavior (`TaintSpec#start` nil) until redeployed.
- Not exempted, and worth revisiting if they become noisy: `schedule` runs (their input is
  the agent's own schedule, but the run reads external systems immediately), `fleet test`
  cases and replay evals (they model real triggers, so their approvals are expected).
