# ADR-0008: OpenAPPA for information-flow control

- **Status:** Accepted
- **Date:** 2026-10-31

## Context

Capability allowlists do not stop an agent that was always allowed to post to Slack from
posting data it just read from a private source because a tool result told it to. The
earlier draft of the design proposed a hand-rolled taint flag ("once untrusted content is
read, writes need approval"), which is coarse and not auditable.

OpenAPPA (MIT, `archestra-ai/openappa`, 0.38.0 as of 2026-10-31, labeled Preview & RFC)
is a deterministic information-flow guardrail: a per-trajectory label of audience × trust
that only narrows, declarative TOML tool contracts (`delta`, `requires`, `effects`,
argument selectors), remedies instead of bare denials (sanitizer, authority, withhold,
subagent), a hook protocol for external agents, and CI validation (`appa describe --check`,
`appa replay`).

## Decision

Adopt OpenAPPA as the data-flow policy layer for every tool call.

- The runtime runs as a sidecar in each sandbox pod; the sandbox agent sends hook events
  over localhost and fails closed.
- `appa.toml` is generated per agent at bundle build from tool-catalog contracts, the
  agent's `policy:` block, and platform policy. A catalog tool without a contract fails
  validation.
- Remedies map onto existing Fleet primitives: authority to the approval flow, sanitizer
  to platform sanitizer services, subagent to Fleet subagents with spawn bindings,
  withhold to confined results.
- The tool-invoke activity returns a structured decision; the workflow drives approvals
  and retries so human waits stay durable.
- `fleet validate` runs `appa describe --check` and `appa replay` over `tests/policy/`.
- Agents can run in `observe` mode during rollout.

## Consequences

- Every catalog tool needs a reviewed contract. This is new authoring work for the
  platform team in Phase 2 and the main cost of this decision.
- The OpenAPPA CLI and runtime image are pinned per platform release; the hook client is
  isolated in one Ruby module because the project changes formats between minors.
- The Fleet gateway gains an authority endpoint and audience-provider endpoints (Slack
  channel members, GitHub collaborators, Kubernetes namespace owners).
- Sidecar overhead per run must be measured; a shared multi-policy host is the fallback.
- The YAML allowlists and CLI regexes remain for capability gating; OpenAPPA governs flow.

## Appendix: formats verified against the source (2026-11-01)

Fleet's integration was first written from the docs site alone. On 2026-11-01 every format
was checked by reading `archestra-ai/openappa` at tag `v0.38.1`, commit
`790a2de43bf0c56c490bff8d5f931ed61cab68ab` (read only: nothing was built or run). Paths
below are in that repository. The pinned version moves from 0.38.0 to 0.38.1.

### Hook wire (`lib/fleet/sandbox/appa/wire.rb`, `client.rb`)

- One endpoint, `POST /hook`, event named in the body; no auth on it
  (`appa-runtime/src/main.rs:613-616`). Management routes `/status`, `/reload`,
  `/policy-key`, `/binary-fingerprint` answer loopback peers only (`main.rs:603-612`,
  `loopback_management_only` at `main.rs:706`); `GET /health` is public and answers `ok`.
  A request with an `Origin` header is refused (403).
- Request: `WireEvent` (`appa-runtime-api/src/wire.rs:509`) = `protocol` (must be `1`,
  `wire.rs:60`), `adapter` (must equal the runtime's `--adapter`), `event`
  (`wire.rs:127`), `root_id`, then only the fields that event reads (`fields_read`,
  `wire.rs:226`); any other field is refused as malformed (409).
- Fleet speaks the `kagent` adapter: it is the one host that owns the review channel
  (`appa-runtime-api/src/lib.rs` `review_channel`), and its raw tool grammar
  (`appa-adapter-kagent/src/lib.rs:94` `identify_tool`) fits Fleet's tools:
  `mcp:<server>/<tool>` and `builtin:<name>`, canonical `mcp/<server>/<tool>` and
  `host/kagent/<name>` (`Fleet::AppaIdentity`).
- Tool results carry `outcome` with one shape per status: `success` + `body`, `failure`
  + `message`, `indeterminate`, `success_without_body`, `success_too_large`
  (`WireOutcome`, `wire.rs:382`); a result repeats the call's `tool` and `arguments`.
- Answer: `WireDecision` (`wire.rs:1252`) = `protocol`, `decision` (`wire.rs:1197`:
  `ack, allow_call, pass_control, deny_call, block, replace_output, deliver_value,
  child_return, context, refuse`) plus `feedback`, `offers`, `review` (deny_call),
  `reason` (block), `output` (replace_output), `value` (deliver_value), `text` (context),
  `class` + `detail` (refuse). Offers are `{offer_id, returns?, input_sanitizer?}`
  (`wire.rs:1214`); an offer that asks a person also appears in `review`.
- Status: 200 for a decision, 409 for `refuse` or a malformed event (`{"error"}`), 400 for
  an unreadable body (`appa-runtime/src/hooks.rs:39-116`). Upstream clients fail closed
  on anything else and wait 120 s (`appa-runtime/src/hook_client.rs:29-72`).
- Previously assumed and wrong: a `session_id` + `data` envelope, `explanation` and
  `offers[].kind/name/hint`, `output` on deliver_value, a session `principal` and
  `agent` (a principal is accepted only with `APPA_SESSION_PRINCIPAL=wire` and must be an
  address), the `child_*`/`spawn_result` shapes (they bind to a spawn the runtime released
  for an `agent:` tool, which Fleet's built-in `spawn_subagent` is not, so Fleet no longer
  sends them), a 3 s timeout and port 8787 for the sidecar.
- Remedy execution (`appa-runtime/src/mcp.rs`; `integrations/kagent/IMPLEMENTATION.md`
  "Remedy-plan execution"): the model calls `execute_remedy_plan(offer_id)`; the host posts
  a `tool_call` for `appa:execute_remedy_plan` with those arguments, which the runtime
  answers `pass_control` and vouches for; the host then calls the MCP tool
  `execute_remedy_plan` on `POST /mcp` (streamable HTTP with a session: `initialize`,
  `notifications/initialized`, `tools/call`; answers come as SSE `data:` lines), and posts
  the control tool's `tool_result`, which the runtime acks. The plan runs inside the
  `/mcp` call (an authority consult runs inside it, and Fleet's is answered at once). The reply is text such as
  `[appa] Authorized. Call the mcp:x/y tool with exactly these arguments to run it: {...}`;
  the model then proposes the call again. Fleet implements this (2026-11-02):
  `execute_remedy_plan` is a tool of every enforcing agent (source `appa`),
  `Fleet::Sandbox::Appa::Client#execute_remedy` runs the three steps, and runtime text is
  spelled back into Fleet tool names (`AppaIdentity.for_model`) before the model reads it.

### Confirmed against the real runtime (2026-11-02)

The v0.38.1 binary (`appa-aarch64-apple-darwin.tar.gz`, SHA-256 checked against the
release's `SHA256SUMS`) and the runtime image (index digest
`sha256:6f41d54852b06a87c786ab4a81be9f63e9b5cd18980225a590f07e36f1eac53d`, whose SLSA
provenance names revision `790a2de`) were run and driven by hand, then by
`spec/e2e/appa_runtime_spec.rb`:

- The hook envelope, decisions and status codes are as above. `session_start` and the tool
  events work with no `prompt` (Fleet sends none) or `turn_end` (Fleet sends one per turn
  since 2026-11-04, below).
- A call whose `delta` would narrow the label is denied first ("deny-then-accept"): even a
  plain read such as a trust-lowering fetch answers `deny_call` with offers to accept the
  narrowing or to take a `tool_output` sanitizer's rewrite. Under enforcement nothing that
  narrows runs until a remedy is executed, which is why remedy execution is required.
- `offers` carry only `offer_id` (no kind): what each offer does is in `feedback` only,
  in the order the offers are listed. Offer ids are new on every proposal. `review` stays
  empty for a URL authority (it lists `hitl` offers only).
- An executed sanitizer offer arms the rewrite: the re-proposed call is allowed and its
  `tool_result` is answered `deliver_value` with `value` the JSON text of the rewritten
  body (a string body comes back as `"\"... [redacted-secret] ...\""`); the label is
  unchanged. A blocked call's later `tool_result` answers `block` "no open dispatch".
- The authority consult is exactly the body below, with no `Authorization` header when the
  binding has no `token_env`. `audience_missing` crosses as a string (`"public"`) though
  the policy lists it. A no-answer reply to the model reads `[appa] authority
  fleet-approval gave no answer; the offer stands and may be executed again`.
- A plain-HTTP loopback binding with no `token_env` loads; the image runs with a read-only
  root and a foreign uid (`--read-only --user 1000`) when `--db` points at a writable
  volume. The image's default command is `runtime --adapter kagent --listen
  0.0.0.0:18787`; Fleet passes its own arguments.

### Policy file (`lib/fleet/controller/appa.rb`, `policies/appa/`, catalog `contracts:`)

- `[policy]` is compiled against `appa-policy/src/raw.rs` (`RawConfig`, line 9), every
  struct `deny_unknown_fields`. Keys: `version` (only `2`, `appa-policy/src/config.rs:17`),
  `trust_chain` (default `["suspicious", "trusted"]`), `boundary`, `tool`, `authority`,
  `sanitizer`, `annotator`, `audience`, `limits`, `deployment` (`raw.rs:28`). The
  invented `agent`, `enforcement`, `session` and `subagent` keys would be refused. There
  is no observe mode upstream; Fleet's observe mode is client side only.
- `[[policy.tool]]` (`raw.rs:134`): `name`, `server`, `description`, `tags`, `delta`,
  `forwards`, `requires`, `effects`, `parameters`, `annotator`. `delta`/`forwards` are
  `{trust, audience}`; `requires` (`raw.rs:161`) is `{trust, audience: {contains},
  effects: {contains, excludes}, attention}`: `includes` does not exist. Effects are free
  names. Argument selectors are part of the name, `tool(arg:pattern)`
  (`appa-engine/src/registry.rs:155-235`); there is no `arguments` key.
- Audience entries: `public`, `internal`, `self`, `@group`, `@provider:selector`, a
  `$arg` placeholder (only as the sole `contains` entry) or a literal reader id
  (`appa-engine/src/label.rs:554-594`). A `@provider:` entry needs an
  `[externals.audience.<provider>]` membership service with matching selector templates,
  probed at start; Fleet runs none, so the Slack-channel, Loki-tenant and Notion-page
  audiences became `internal` until it does.
- Sanitizers (`raw.rs:213`): `name`, `on` (`tool_input` / `tool_output`), `hint`,
  `tags`, `permits` with exactly one of `audience {from, to}` / `trust {from, to}`. A
  `tool_output` sanitizer needs `deployment.confined_results` or `context_control`, so
  Fleet lists every tool as a confined result. `redact-email` and `redact-secrets` are
  real builtins (`appa-runtime/src/builtins.rs:39-64`).
- Authorities (`raw.rs:187-209`): `name`, `hint`, `tags`, `permits` with `trust_below`,
  `audience_missing`, `effects_containing` (waives `requires.effects.excludes` only),
  `attention` (`["*"]` alone or names).
- `[externals]` (`appa-runtime/src/config.rs:1073` `RawExternals`): `timeout_ms` and
  `max_body_bytes` are required; bindings under `authorities`, `sanitizers`,
  `annotators`, `audience`, `context`, each exactly one of `url` (+ `token_env`),
  `command`, `builtin` (`RawBinding`, line 1164). A `url` must be https unless loopback
  (`validated_url`, line 2533; loopback is a loopback IP or `localhost`); `token_env` is
  optional and, when given, must be one `APPA_*` variable, not `APPA_PROVIDER_*`, set at
  load (`resolve_token`, `endpoint_token_variable`, line 2600). Fleet binds
  `fleet-approval` to `http://127.0.0.1:18788/appa/authority` with no `token_env` (the
  relay, below).

### Authority (`Fleet::Gateway::Authority`, `POST /appa/authority`)

- The runtime POSTs to the bound `url` as written, no redirects, with
  `Authorization: Bearer <token_env value>` when the binding names one, else no
  `Authorization` (`appa-runtime/src/external.rs:368, 704-720`); a loopback URL uses a
  client that ignores proxies.
- Body (`appa-runtime/src/consult.rs:171`): `{version: 1, kind: "authority", name,
  declaration: {hint?, permits: {trust_below?, audience_missing?, effects_containing,
  attention}}, artifact: {tool, arguments, requirements}}` (lines 249, 283, 318). It
  carries no session, call id or label (header comment, lines 1-12).
- Answer: `{version: 1, answer: {ruling: "approve" | "deny", reason?}}`, both levels
  `deny_unknown_fields` (`external.rs:154`, `consult.rs:376`). A non-2xx, timeout,
  malformed or oversized answer is "no answer": the call stays blocked and the offer can
  be executed again (`external.rs:1-60`). There is no deferred or polling mode; the whole
  request is bounded by `externals.timeout_ms`.
- Fleet's fix: the authority relay (`Fleet::Sandbox::Appa::Relay`). The policy binds the
  authority to the sandbox worker's relay on the run's own loopback
  (`http://127.0.0.1:18788/appa/authority`, `Fleet::AppaIdentity::RELAY_URL`); the
  runtime holds no credential. The relay forwards the consult body unchanged to the
  gateway's `POST /appa/authority` with the run's bearer token
  (`FLEET_APPA_AUTHORITY_TOKEN = <run>.<HMAC-SHA256(appa secret, run)>`, minted by control
  in both sandbox modes) and returns the gateway's status, body and
  `X-Fleet-Approval-Request` header unchanged. So the run comes from the token, the call
  is matched by tool and arguments, the request id rides a response header, and no TLS
  is needed between the sidecar and the gateway (the relay reaches the gateway at its
  in-cluster URL; `FLEET_APPA_AUTHORITY_URL`, default `FLEET_GATEWAY_URL` +
  `/appa/authority`). A gateway it cannot reach is 502 and an unconfigured relay 503, both
  no answer upstream. Anything on the pod's loopback can post to the relay too; it can
  only open an approval request in its own run, which a person still decides. The relay
  listens only while its sandbox executes a remedy (below). Timeouts widen outwards, and
  are short because the gateway answers at once: the relay's forward
  (`AppaIdentity::RELAY_TIMEOUT_SECONDS`, 20) < `externals.timeout_ms` (30 000) <
  `AppaIdentity::REMEDY_TIMEOUT_SECONDS` (60), which bounds the `/mcp` call and the remedy
  tool.
- An approval the gateway opens for a consult (`<run>:appa:<digest>`) has the
  workflow-raised shape: the run's turn, the plan's approvers and channel, the credential
  the call runs with, an expiry of the plan's `approvals.timeout`, the same approval message
  (posted once per request to the run's Slack thread, through the gateway's Slack sink), and
  an `approval.requested` audit event with `request_id`, `call`, `credential`, `risk`,
  `sink` (the sink that posted it; nil when posting failed), `duplicate` and
  `source: "appa"`. The person's wait is durable (next section). Slack clicks, UI decisions
  and API signals on these ids are recorded by the gateway (`Authority#record_decision`, a
  conditional write) and then signaled to the run's workflow. A consult that finds an
  undecided request whose expiry passed (its run's wait was canceled, say) renews the
  expiry with a conditional write, so a decision recorded in the same instant is kept, and
  posts nothing twice.

### Durable human wait, `turn_end` and local relays (2026-11-04)

Checked in the same source (`v0.38.1`, `790a2de`) and against the pinned runtime:

- "No answer" from a URL authority. `Externals::post` (`appa-runtime/src/external.rs`)
  turns any non-2xx into `NoAnswerReason::NonSuccess` before reading the body ("whatever
  the body holds, the outcome is the status"); a transport error or timeout is
  `Transport`/`Timeout`, a malformed 2xx `Malformed`. `api/session.rs` maps every one of
  those to `Abstention::Unanswered` (only `Unreachable`, which a URL binding never
  produces, and `Unregistered` differ), and `engine.rs` answers the remedy
  `[appa] authority fleet-approval gave no answer; the offer stands and may be executed
  again` with nothing appended to the trajectory. So a prompt non-2xx is the clean signal:
  no body is parsed, nothing waits on a timer, and the response is kept with its status in
  the consult transcript. Fleet's gateway answers 409 with the request id in
  `X-Fleet-Approval-Request` (`AppaIdentity::PENDING_STATUS`).
- The offer stands across the wait. `Engine::offer_consults` (`appa-engine/src/engine.rs`)
  refuses an offer only when it is unknown, elsewhere, ended, or stale (its basis changed),
  and an unanswered consult changes nothing. The vouch a remedy needs is per turn
  (`api/host.rs`: `TurnEnded` drops held vouches), but Fleet posts the vouch and runs `/mcp`
  inside one `tool.invoke`, so it never crosses a turn. After the decision the workflow
  executes the same offer id again; the consult carries the same tool and arguments (offer
  ids are new per proposal, the call is not), so the gateway answers from the decided row.
- `turn_end` reads `root_id` (and `child_id`) only (`appa-runtime-api/src/wire.rs`
  `fields_read`) and is always answered `ack` (`hooks.rs` `turn_end`). It closes, as
  `Indeterminate`, every call the runtime released but never got a result for
  (`Session::on_turn_end`), which otherwise stays open for the life of the trajectory, and
  drops the turn's unspent vouches and return declaration (`record_turn_end`). It does not
  retire offers. Fleet sends it once per Fleet turn that ran a sandbox call: the
  `tool.turn_end` activity runs after the turn's results are appended and before the turn
  boundary, so compaction and continue-as-new (both at the boundary) always follow it.
- Consults happen only inside a remedy's `/mcp` call (`OfferConsult::Authorities` is
  reached from offer execution only), and the `/mcp` call returns after the consult is
  answered. The relay therefore listens only while its sandbox executes a remedy
  (`Relay#hold`), which makes the port a lock: local sandboxes, which share one runtime and
  so one policy and one relay port per host, take turns on it, each forwarding with its own
  run token, instead of the second refusing to start.

### Subagents and the runtime's child events (2026-11-08)

Probed by hand against the pinned v0.38.1 runtime image (kagent adapter, the e2e policy
plus one `agent/fleet/child` contract), before Fleet's subagents were built (design §12):

- `child_start` and `child_end` need a `child_id` and read no `call_id`
  (`ChildStart carrying call_id, which that event reads nowhere`); `spawn_result` repeats
  the spawn's `tool`, `arguments` and `call_id` and needs an `outcome`, like a
  `tool_result`.
- A `builtin:spawn_subagent` call is just a host tool (`host/kagent/spawn_subagent`): it
  needs a contract like any other and prepares nothing.
- An `agent:<ns>/<name>` call is a delegation: without a contract naming the agent it is
  denied (`delegation to agent/fleet/child is not declared by the policy: an agent runs as
  a child only under a contract that names it`); with one it is allowed, but a following
  `child_start` for that root is still refused `spawn_not_taken` ("no prepared fork to open
  this child") under every `child_id` tried (the call id, `<root>/<call id>`, the agent's
  names), the child's `tool_call` is denied with the same text, and `child_end` answers
  `block` "APPA cannot check this subagent's return". Preparing the fork evidently takes
  more of the kagent spawn protocol than the hook wire shows (the deny feedback speaks of a
  return declaration with a floor and a sanitizer), which the source would have to settle.
- Whatever that protocol is, the child's events go to the parent's runtime under the
  parent's `root_id`. Fleet's runtime is a per-pod sidecar on loopback, its `/hook` has no
  authentication, and a child runs in a pod of its own, so a child's sandbox cannot reach
  its parent's runtime without exposing an unauthenticated hook across pods.

So Fleet does not use the child events, and enforces the inheritance with the parent's
runtime instead (`lib/fleet/sandbox/builtin_hooks.rb`, design §12):

- The parent's `spawn_subagent` and `await_subagents` calls are posted to the parent's
  runtime as `builtin:<name>` `tool_call`s (`tool.builtin_call`) before anything starts.
  `spawn_subagent`'s contract requires `trust: trusted` and an audience containing
  `internal`, which is what a fresh child session starts with, so a child is never less
  restricted than its parent was at the spawn; a parent below that floor gets the
  `fleet-approval` authority offer (a person decides) or no remedy. The allowed call's
  idempotency key is the `spawn_binding`; the brain refuses to prepare a child whose
  binding does not name an allowed `spawn_subagent` record of the parent, and a child run
  without a binding refuses to start.
- The children's answers enter the parent's context only as the `tool_result` of that
  spawn (with `wait`) or of the `await_subagents` call (`tool.builtin_result`), so the
  runtime can rewrite or block them; a spawn without `wait` reports the child's handle as
  its result at once, closing the call before the turn ends.
- Not covered: the child's own narrowing does not flow back into the parent's label (the
  runtime would apply it at `spawn_result`), and `subagent_returns` sanitizers are still not
  emitted. Both need the runtime's spawn protocol and a way for a child to reach its
  parent's runtime (a shared multi-policy host, open question 9).

### CLI and replay (`lib/fleet/controller/appa_cli.rb`, `tests/policy/*.appa`)

- One binary, `appa`, package `appa` (`appa-runtime/Cargo.toml`). `describe`
  (`appa-runtime/src/bin/appa.rs:74`) takes `--config`, `--adapter` (default
  `claude-code`), `--check`, no `--json`; exit 1 only with `--check` on an incomplete load
  (`bin/appa.rs:510-514`). `replay` (`bin/appa.rs:108`) takes `--config`, `-v`, `--json`
  (JSON lines plus a summary line), `--live-remedies`, and paths; exit 0 / 1 mismatch / 2
  could not run (`appa-runtime/src/replay.rs:760`).
- Replay files are `.appa`, found recursively (`replay.rs:1006-1043`). Grammar
  (`replay.rs:191-430`): `<canonical tool> {`, one `key: <JSON value>` per line, `}`, an
  optional `expect allow | withhold | deny | authority [name] | sanitizer [name]`
  (`replay.rs:369-375`); `#` comments; `appa/do_something { requires: {...} }` checks a
  requirement alone. No session block: a trajectory starts at the policy's starting label.
  `deny` passes only with no offers (`replay.rs:100`); authorities and sanitizers are
  answered by an approving stand-in unless `--live-remedies`.
- Install: upstream documents `curl -fsSL https://openappa.com/install.sh | sh` (release
  binaries by tag, SHA256-checked; `scripts/appa-install.sh`) and
  `cargo install --locked --path appa-runtime` from a checkout (`appa-runtime/README.md:33`),
  Rust 1.96 (`mise.toml`). CI downloads the v0.38.1 release's prebuilt
  `appa-x86_64-unknown-linux-gnu.tar.gz` pinned by SHA-256 (release tag commit `790a2de`).
- Checked with the real release binary (2026-11-01, `appa 0.38.1`, aarch64-apple-darwin):
  `describe --check` loads the generated policy (all 14 example tools under canonical
  names) and `replay` ran all 8 steps of the example's `basic.appa` green. Loading
  requires every `token_env` a binding names to be set, so `fleet validate` still supplies
  placeholders for any it finds, though Fleet's own bindings name none since the relay.

### Runtime deployment (`lib/fleet/control/sandbox/manifests.rb`)

- The image (`appa-runtime/Dockerfile`) has entrypoint `appa`; the server is
  `appa runtime --adapter <a> --config <f> --db <f> --listen <addr>`
  (`appa-runtime/src/main.rs:28-82`, default listen `127.0.0.1:8787`). Upstream publishes
  it at `europe-west1-docker.pkg.dev/friendly-path-465518-r6/appa-public/appa-runtime`,
  tag `v<version>` (`charts/appa-runtime/values.yaml`), built from source in CI with SLSA
  provenance; it is pullable anonymously. Fleet pins v0.38.1 by index digest
  `sha256:6f41d54852b06a87c786ab4a81be9f63e9b5cd18980225a590f07e36f1eac53d` (amd64 and
  arm64). Startup loads the policy, resolves every `token_env` and probes audience
  sources; any failure stops it.
- In the pod the sidecar listens on `127.0.0.1:18787` with its trajectory log on a volume
  of its own (`/var/lib/appa`), not the scratch the agent's commands write to, and no
  environment: the sandbox container holds the run's authority token for the relay.

### Confirmed since, and still open

Confirmed by the real binary and runtime (2026-11-02): the generated `appa.toml` passes
`describe --check` and the example's replay; `host/kagent/<name>` and `mcp/<s>/<t>` names
resolve for the raw spellings Fleet sends; untagged `fleet-approval` is offered for an
untagged tool; `confined_results` listing every tool lets a `tool_output` sanitizer rewrite
a result; the image runs read-only under a foreign uid. TLS to the gateway is no longer
needed (the relay).

Still open:

- `hitl` authorities and the `ruling` field (Fleet's approvals go through the URL
  authority instead), the runtime's spawn protocol (`agent:` tools, `child_*`; see
  "Subagents" above for what Fleet does instead), audience membership services, and
  context sources.
- `prompt`: Fleet still sends none (a run's input is its trigger, not a user turn), so the
  runtime's prompt mark never rises. Closed on 2026-11-04: turn scoping (`turn_end` per
  Fleet turn), the durable human wait, and concurrent local sandboxes (relay held per
  remedy).

### Taint escalation (2026-11-08)

Taint escalation (design §16) is the trust half of the contracts above, not a second
policy: the controller resolves `delta.trust` and `requires.trust` into the plan's
`TaintSpec` in the same build that writes `appa.toml`. The runtime enforces it for an
enforcing agent; the workflow enforces it from the plan for an observing one (the runtime
has no observe mode) and annotates YAML-gated shell writes. Checked with the v0.38.1
binary and runtime:

- `appa replay` of `examples/k8s-alert-triage/tests/policy/basic.appa` allows
  `host/kagent/shell` for `kubectl rollout undo` after a trust-lowering read: one shell
  contract cannot single out a write command (argument selectors are globs, `appa-engine`
  `registry.rs` `parse_tool_selector`), so the YAML `require_approval` pattern is what gates
  it, and the workflow names the tainted inputs in that approval.
- In `spec/e2e/appa_runtime_spec.rb` the runtime blocks the deploy after the accepted fetch
  (`trust is suspicious, below the required floor trusted`), and the approval the gateway
  opens for its consult names that fetch (`tainted_by`, replayed from the run's recorded
  calls, since the consult carries no session or label).
- Still open: the workflow does not see a sanitizer's admission, so under enforcement it may
  name an input the runtime no longer counts (explanation only; the runtime decides). A
  YAML-gated catalog tool whose contract also requires trust would, under enforcement, be
  approved by the workflow and then blocked by the runtime; the gateway answers that consult
  from the workflow's decided request, but the model's re-proposal is a new call that the
  YAML gate asks about again. No catalog contract does this today.
