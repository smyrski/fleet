# Fleet: Agent Deployment Platform

**Status:** Draft v0.1
**Date:** 2026-10-31

## 1. Summary

Fleet lets a team ship an operational AI agent by opening a pull request. The PR contains a
`agent.yaml` (what the agent is allowed to do, what triggers it, what it may spend), an
`agent.md` (its instructions), optional `skill.md` files, and optional Python or Ruby scripts
for deterministic steps. Once merged, the agent is live: Alertmanager, Grafana, Slack, cron,
or the API can start a run.

The platform owns everything the agent author should not have to think about:

- durable, resumable execution (Temporal)
- tool access through platform tool services (API-backed MCP servers), team MCP servers, and
  local scripts
- short-lived credentials (HashiCorp Vault)
- model and provider routing, fallbacks, and context management
- cost budgets, loop detection, and subagent control
- approvals, audit, observability, and testing

The agent author writes a prompt, a YAML file, and maybe a script. That is the whole product
surface for them.

## 2. Goals and non-goals

### Goals

1. **PR-driven deployment.** Defining and changing an agent is a code review, with CI
   validation and policy checks. No console clicking.
2. **Durable by default.** A run survives worker restarts, provider outages, and multi-hour
   waits for a human. Authors never write retry or checkpoint code.
3. **Least privilege, short-lived.** Every credential an agent touches is issued per run from
   Vault, scoped to the agent's declared needs, and revoked at run end.
4. **Explicit capabilities.** An agent can only call the MCP tools, shell text tools, and scripts named in
   its YAML. Nothing is ambient.
5. **Controlled delegation.** Agents can spawn subagents, but a subagent can never exceed its
   parent's tools, credentials, or budget, and killing a parent kills the tree.
6. **Cost visibility and hard caps** at run, agent, team, and platform levels.
7. **Provider independence.** Multiple providers and models, swappable per agent via config,
   with platform-managed aliases so authors do not hardcode model IDs. Hosted APIs and
   self-hosted inference (NVIDIA Triton, vLLM) sit behind the same interface.
8. **Testable agents.** Fixture-based tests and evals run in CI on the agent's PR.

### Non-goals (for v1)

- A general chat product for end users. Fleet is for operational and automation agents.
- Long-term semantic memory or RAG infrastructure. Agents get a simple KV memory in v1.
- A visual workflow builder. YAML and Markdown are the interface.
- Training or fine-tuning models.
- Running arbitrary untrusted third-party agents. Agents are authored by people inside the
  organization and reviewed via CODEOWNERS.

## 3. Example flows

### Alert triage

1. Alertmanager fires `KubePodCrashLooping` for `payments/api` and POSTs to the Fleet gateway.
2. The gateway verifies the HMAC, computes a dedupe key from the alert fingerprint, and starts
   a Temporal workflow for the `k8s-alert-triage` agent. A second notification for the same
   fingerprint is a no-op because the workflow ID already exists.
3. The workflow starts a sandbox pod from the platform base image and begins the agent loop.
   Control issues the run's Vault token and, under it, the tool token the platform tool
   services lease with (§10).
4. The agent calls the `loki.query` and `kubernetes.describe` tools, which lease the run's
   read-only Loki and Kubernetes credentials in the control plane (the sandbox never holds
   them), calls the `github.recent_deploys` tool, and runs the author's
   `scripts/crash_signature.py` to classify the stack trace.
5. The agent posts a triage summary in the `#payments-oncall` Slack thread with a proposed
   action: roll back the last deploy.
6. Rollback is a mutating action gated by `approvals`. The Slack message carries Approve and
   Deny buttons. An approval sends a Temporal signal; the agent proceeds. No approval within
   30 minutes means deny, and the run ends with a summary.
7. All credentials are revoked, costs are settled, and the transcript is linked in the thread.

### Slack request

1. An engineer types `@fleet release-notes for payments-api v2.14`.
2. The Slack bot maps the mention to the `release-notes` agent and starts a run with the
   thread as its conversation channel.
3. The agent asks a clarifying question in the thread. The workflow waits on a signal. Replies
   in the thread are injected as messages.
4. The agent posts the draft and ends.

### Scheduled report

A Temporal Schedule starts the `cost-anomaly-report` agent every weekday at 08:00, which
queries billing data through an MCP tool, runs a Ruby script to compute week-over-week deltas,
and posts to Slack.

### Database condition

A `database` trigger polls `payment_retries` every minute for rows whose retries are
exhausted. Each new row starts a run of `retry-exhausted-review`, which looks up the merchant,
checks recent gateway errors through the Loki tool, and files a ticket or posts to Slack with
a recommended action. The poller's cursor lives in the registry, so a restart never replays
rows.

## 4. Architecture overview

```
                 ┌──────────────────────────────────────────────────────────────────┐
                 │                          Agents repo(s)                          │
                 │  agents/<name>/{agent.yaml, agent.md, skills/, scripts/, tests/} │
                 └───────────────┬──────────────────────────────────────────────────┘
                                 │ PR → CI validate/policy/test → merge
                                 ▼
┌─────────────┐   ┌─────────────────────────┐    ┌─────────────────────────────────┐
│  Triggers   │   │  Controller (GitOps)    │    │  Registry (Postgres + blob)      │
│ Alertmanager│   │  - build agent bundle   │───▶│  agent versions, triggers,       │
│ Grafana     │   │  - generate Vault policy│    │  budgets, runs, costs, audit     │
│ Slack       │   │  - register triggers    │    └─────────────────────────────────┘
│ GitHub      │   └─────────────────────────┘                     ▲
│ PagerDuty   │                                                   │
│ Cron, DB    │   ┌─────────────────────────┐                     │
│ API / CLI   │──▶│  Gateway                │                     │
└─────────────┘   │  authn, normalize,      │                     │
                  │  dedupe, route, start   │                     │
                  └───────────┬─────────────┘                     │
                              │ StartWorkflow / Signal            │
                              ▼                                   │
                  ┌─────────────────────────┐                     │
                  │  Temporal               │                     │
                  │  AgentRunWorkflow       │                     │
                  │  (+ child workflows     │                     │
                  │   for subagents)        │                     │
                  └───┬──────────────┬──────┘                     │
          task queue: │ brain        │ task queue: sandbox-<run>  │
                      ▼              ▼                            │
        ┌──────────────────┐  ┌──────────────────────┐            │
        │  Brain workers   │  │  Sandbox (per run)   │            │
        │  - LLM calls     │  │  - Temporal worker   │            │
        │  - model router  │  │  - MCP clients       │            │
        │  - budget checks │  │  - CLI exec          │            │
        │  - transcript IO │  │  - scripts MCP srv   │────────────┘
        └────────┬─────────┘  │  - Vault token (run) │  costs, audit, transcript
                 │            └──────────┬───────────┘
                 ▼                       ▼
        ┌──────────────────┐   ┌──────────────────┐   ┌──────────────┐
        │ Model providers  │   │ MCP servers      │   │ Vault        │
        │ Anthropic, OpenAI│   │ loki, prom, k8s, │   │ dynamic creds│
        │ Bedrock, Vertex, │   │ github, http,    │   │ per run      │
        │ Azure, Triton    │   │ scripts, ...     │   └──────────────┘
        └──────────────────┘   └──────────────────┘
```

### Components

| Component | Responsibility |
|---|---|
| **Controller** | Watches the agents repo. Validates PRs, builds immutable agent bundles on merge, generates Vault policies and Temporal Schedules, writes to the registry. |
| **Control plane (Rails)** | One Rails application hosting the registry (ActiveRecord on Postgres), the gateway and authority endpoints, the HTTP-mounted platform MCP servers at `/mcp/<name>`, and later the UI (ADR-0009). |
| **Registry** | ActiveRecord models for agent versions, trigger bindings, budgets, runs, cost ledger, approvals, audit events. Object storage for bundles, transcripts, and large tool outputs. |
| **Gateway** | Ingress for all trigger sources. Authenticates, normalizes to a `TriggerEvent`, dedupes, applies concurrency policy, starts or signals workflows. Hosts the Slack bot. |
| **Temporal** | Self-hosted on the same Kubernetes cluster. Durable execution. One `AgentRunWorkflow` per run. Subagents are child workflows. Database pollers, quota, and reaper workflows also live here. |
| **Brain workers** | Stateless workers for LLM activities: model routing, budget enforcement, transcript read/write, compaction. |
| **Sandbox** | Per-run isolated environment that runs tool activities: MCP clients, the text-only shell, scripts. Holds the run's Vault token (for team servers and scripts) and its mount bearer for the platform tool services, never their credentials. Is itself a Temporal worker on a run-specific task queue. |
| **Tool catalog** | Platform tool services (MCP servers mounted in the control plane that call service APIs directly, ADR-0011) and team MCP servers, each with declared credential needs and risk classification. Teams can contribute via the same repo. |
| **UI + CLI** | `fleet` CLI for local validate/test/run, a web UI for run transcripts, costs, approvals. |

## 5. Agent definition

### 5.1 Repository layout

```
agents/
  k8s-alert-triage/
    agent.yaml              # required: capabilities, triggers, budget, model
    agent.md                # required: system instructions
    skills/                 # optional: on-demand knowledge, loaded by name
      loki-query-patterns.md
      payments-runbook.md
    scripts/                # optional: deterministic helpers, exposed as MCP tools
      crash_signature.py
      deploy_window.rb
      requirements.txt
      Gemfile
    tests/
      cases/
        crashloop_oom.yaml
      fixtures/
        loki_oom.json
skills/                     # shared skills referenced by multiple agents
  kubernetes-basics.md
tools/                      # team-contributed MCP server catalog entries
  loki/tool.yaml
policies/                   # OPA/Rego policies evaluated in CI
  budget_caps.rego
  credential_scopes.rego
CODEOWNERS
```

One agents repo per organization is the default. Per-team repos are supported by pointing
the controller at several repos; the agent name is namespaced by team either way.

### 5.2 `agent.md` and `skill.md`

`agent.md` is the system prompt. Plain Markdown with a small YAML front matter block for
things the platform needs to know:

```markdown
---
name: k8s-alert-triage
summary: Triage Kubernetes alerts and propose remediation.
---

You are an SRE triage assistant for the payments team ...

## Procedure
1. Identify the failing workload from the alert labels.
2. Pull the last 200 log lines ...
```

`skill.md` files are reusable knowledge the agent loads on demand rather than carrying in
every prompt. Each has front matter with `name` and `description`. The platform injects a
list of available skill names and descriptions into the system prompt and exposes a built-in
`load_skill` tool. This keeps base context small and lets several agents share a runbook.

The platform appends its own fixed preamble to every system prompt: tool-use conventions, the
budget remaining, how to ask for approval, how to end a run, and a warning that tool outputs
are untrusted data.

### 5.3 `agent.yaml`

Full example. Every field below is explained in later sections.

```yaml
apiVersion: fleet/v1
kind: Agent
metadata:
  name: k8s-alert-triage
  team: payments
  owners: ["@payments-oncall"]          # Slack group / GitHub team for approvals + notifications
  description: Triage Kubernetes alerts for payments services.

spec:
  instructions: agent.md
  skills:
    - skills/loki-query-patterns.md
    - skills/payments-runbook.md
    - shared: kubernetes-basics          # from top-level skills/

  model:
    primary: default-smart               # platform alias, see §10
    fallbacks: [anthropic/claude-sonnet-5-5, triton/llama-3-3-70b-instruct]
    params:
      temperature: 0.2
      max_output_tokens: 4096
    routing:
      cheap_turns_after: 20              # switch to default-fast after N turns
      cheap_model: default-fast

  triggers:
    - type: alertmanager
      match:
        labels:
          namespace: payments
          severity: [critical, warning]
      dedupe_key: "{{ alert.fingerprint }}"
      on_resolve: signal                 # signal the running workflow; it may finish early
      concurrency:
        policy: dedupe                   # dedupe | queue | parallel | reject
        max_parallel: 5
    - type: slack
      mention: triage                    # "@fleet triage <text>"
      channels: ["#payments-oncall"]
    - type: schedule
      cron: "0 8 * * 1-5"
      timezone: America/New_York
      input: { mode: daily-review }
    - type: database
      credential: payments-db-ro         # name from credentials: below
      target: postgres://payments-replica.internal:5432/payments   # no credentials in the URL
      query: |
        SELECT id, merchant_id, failed_at
        FROM payment_retries
        WHERE status = 'exhausted' AND failed_at > :cursor
        ORDER BY failed_at
        LIMIT 500
      cursor: { column: failed_at, initial: now }
      interval: 1m
      mode: per_row                      # per_row | batch | condition (with cooldown:, default interval)
      dedupe_key: "{{ row.id }}"
    - type: queue                        # §7.5; Amazon SQS, read with the platform's own AWS role
      queue: https://sqs.us-east-1.amazonaws.com/123456789012/payments-disputes
      dedupe_key: "{{ message.dispute_id }}"   # default: FIFO dedup id, else the SQS message id
      visibility_timeout: 60s
    - type: api                          # fleet run k8s-alert-triage --input ...
      allowed_callers: ["team:payments", "svc:incident-bot"]

  tools:
    mcp:
      - ref: loki                        # catalog entry
        allow: [query, label_values]     # tool-level allowlist within the server
        constraints:
          query: { tenant: payments }    # parameter pinning
        credentials: [loki-token]        # the only credentials this server uses (§9.2)
      - ref: prometheus
      - ref: kubernetes                  # platform tool service; leases in the control plane
        allow: [get, describe, events, pod_status, rollout_undo]
        constraints:
          "*": { namespace: ["payments", "payments-canary"] }
        credentials:
          read: [k8s-payments-ro]        # every read tool
          write: [k8s-payments-rollback] # write tools; gated, leased only for an approved call
      - ref: github
        allow: [list_recent_deploys, get_pr]
        credentials: [github-app]
    cli:                                 # the `shell` tool: text tools only, no credentials (§9.3)
      commands: [jq, grep]
      policy:
        allow:
          - "^jq "
          - "^grep "
    scripts:                             # exposed as the agent-local MCP server "scripts"
      - path: scripts/crash_signature.py # tool schema derived from type hints + docstring
      - path: scripts/deploy_window.rb   # tool schema derived from Sorbet sig + description
        timeout: 30s
        credentials: [github-app]
    builtins: [ask_human, post_message, load_skill, remember, recall, finish]

  credentials:                           # compiled into Vault policy on merge
    - name: k8s-payments-ro
      engine: kubernetes
      role: payments-readonly
      namespace: payments                # Vault issues the service account token in it
      ttl: 30m
    - name: k8s-payments-rollback
      engine: kubernetes
      role: payments-rollback
      namespace: payments
      ttl: 10m
      require_approval: true             # leased only for a call whose approval is recorded
    - name: github-app
      engine: github                     # custom plugin / broker, installation token
      repos: ["org/payments-api"]
      permissions: { contents: read, pull_requests: read }
    - name: loki-token
      engine: kv
      path: secret/fleet/loki/payments   # static, last resort; <mount>/<path> (§10)
    - name: payments-db-ro
      engine: database
      role: payments-readonly
      ttl: 15m

  sandbox:                               # always the platform base image (§9.1)
    resources: { cpu: "1", memory: 2Gi, scratch: 512Mi }   # scratch = tmpfs, the only writable path
    egress:                              # tool services are reached through the control plane
      allow:
        - api.github.com:443             # for the deploy_window script
    lifetime: per_run                    # per_run | per_step
    isolation: strong                    # strong | standard; mapped to a RuntimeClass per cluster, see §9.1

  budget:
    max_usd: 5.00                        # hard cap for this run incl. subagents
    max_turns: 60
    max_tool_calls: 150
    max_wallclock: 2h
    on_exhausted: summarize_and_stop     # summarize_and_stop | stop | downgrade_model
  quotas:                                # enforced across runs, in registry ledger
    daily_usd: 200
    monthly_usd: 3000

  subagents:
    enabled: true
    max_depth: 2
    max_concurrent: 3
    max_total: 10
    allowed: [log-digger, deploy-historian]   # named agents; tools intersected with parent's
    budget_share: 0.5                    # a child may receive at most 50% of parent's remaining budget

  approvals:
    approvers: ["@payments-oncall"]
    channel: "#payments-oncall"
    timeout: 30m
    on_timeout: deny

  policy:                                # OpenAPPA, see §9.6
    enforcement: enforce                 # enforce | observe
    principal: trigger                   # trigger (Slack user / service) | team
    audience:
      internal: ["@slack:channel/#payments-oncall", "@github:repo/org/payments-api"]
    sanitizers: [redact-secrets, redact-email]
    authorities: [fleet-approval]
    subagent_returns: [check, attest-schema]

  output:
    slack:
      channel: "#payments-oncall"
      thread_per_run: true
    retain_transcript: 90d

  memory:
    scope: agent                         # none | agent | team
    max_entries: 500                     # writes need no approval; all writes are audited
```

### 5.4 Validation and policy

CI on every agent PR runs `fleet validate`, which performs:

1. **Schema validation** of `agent.yaml` against the published JSON Schema for `fleet/v1`.
2. **Reference checks**: every `tools.mcp.ref` exists in the catalog; every `allow` entry is a
   real tool on that server; every catalog credential need is bound to exactly one credential
   the entry names (§9.2), approval-gated ones only to a tool service's `write` list; every
   shell command is a text tool (§9.3); every kubernetes credential names its `namespace`;
   every `kv` path is
   `<mount>/<path>` (§10); every script path exists and a tool schema can be derived from
   its signature; every skill path resolves; every `database` trigger is a single read-only
   statement; every `queue` trigger names a credential-free SQS URL, a batch SQS allows, a
   visibility timeout in range and a dedupe key that names the message (§7.5).
3. **Policy checks** (OPA): budget caps within team limits, credential roles permitted for the
   requesting team, no `deny`-listed tools, mutating tools require either `require_approval`
   or an explicit `policies/exceptions` entry, egress hosts on the allowed domain list.
4. **Prompt lint**: `agent.md` under a size limit, no secrets, required sections present.
5. **Tests**: the agent's `tests/cases` run against recorded fixtures (see §15).
5a. **Information-flow policy**: the generated `appa.toml` passes `appa describe --check`
   and the agent's `tests/policy/` replay files pass `appa replay` (see §9.6).
6. **Diff summary** posted to the PR: new tools, new credentials, budget changes, trigger
   changes, with a "privilege increased" label when applicable so reviewers notice.

CODEOWNERS routes `credentials:` and `tools:` changes to the platform/security team in
addition to the owning team.

## 6. GitOps lifecycle

```
PR opened ──▶ CI: validate + policy + tests ──▶ review ──▶ merge
                                                             │
                                                             ▼
                                            Controller: build bundle
                                            - tar agent dir, resolve scripts deps
                                              (pip/bundler lock), pin catalog versions
                                            - content hash → version id
                                            - push bundle to object store
                                            - render Vault policy + role bindings
                                            - upsert triggers (gateway routes, Temporal Schedules)
                                            - mark version "active"
```

- **Bundles are immutable and content-addressed.** A run records the exact bundle hash it used,
  so a transcript can always be reproduced against the same prompt and scripts.
- **Rollout:** by default a merge replaces the active version for new runs; in-flight runs keep
  their pinned bundle. `metadata.rollout: canary` sends a percentage of triggers to the new
  version for a period and compares cost and outcome metrics before promotion.
  Implemented (Phase 3) as follows:
  - *Deploy* (`Rollout::Manager#deploy`, one registry transaction under the agent's
    `rollout:<team>/<name>` row lock): a canary registers the new version inactive and opens
    a `rollouts` row (stable hash, candidate hash, the `metadata.canary` spec). A partial
    unique index allows one active rollout per agent; a newer deploy or a pin supersedes it.
  - *Routing* (`Rollout::Router`): the gateway sends a trigger to the candidate when
    `SHA-256("<rollout id>:<dedupe key>")` (first 32 bits, mod 10 000) falls below
    `percent × 100`. The split is stateless and deterministic, so retries and every event of
    one alert stay on one version, and every gateway replica agrees. Admission reads the
    rollout row once and takes both versions by hash, never by the `active` flag, so a
    decision committing concurrently cannot hand a trigger a mix. The run row records the
    bundle; the `trigger_accepted` audit event records the rollout id and arm.
  - *Measures* (`Releases#version_stats`): per version, the root runs started since the
    rollout began: finished (terminal, not canceled), failed (`failed`,
    `budget_exhausted`), running, summed spend, approval requests and denials.
  - *Decision* (`Rollout::Criteria`, integer math): nothing before `min_runs` finished
    canary runs; then roll back at once when the candidate's failure rate or denial rate
    exceeds the stable one by more than its margin (percentage points), or its mean cost per
    run by more than `max_cost_increase_pct`; otherwise promote after `duration`, and with
    `require_eval` only once the candidate bundle's latest replay eval passed (§15). The
    control worker applies it every `FLEET_ROLLOUT_SWEEP_SECONDS` (default 60) from a
    Temporal Schedule (`RolloutSweepWorkflow`) for rollouts with `auto: true`; a decision is
    a conditional update (`WHERE status = 'active'`), so a sweep and a person racing decide
    once.
  - *By hand*: `fleet agent status|promote|rollback|pin`, the gateway API
    (`GET /api/agents/:team/:agent/rollout`, `POST .../rollout/promote`,
    `POST .../rollout/rollback`, `POST /api/agents/:team/:agent/pin`, `api` bearer secret),
    and the Promote and Roll back buttons on the agent page of the web UI. Every deploy,
    decision and pin is an audit event naming its actor.
- **Rollback** is `git revert`, which produces a new bundle, or `fleet agent pin <name> <hash>`
  as a break-glass action recorded in audit.
- **Vault policy generation:** the controller owns a Vault namespace (or path prefix) and
  applies policies and roles through Terraform or the Vault API. The generated policy is
  committed back to a `generated/` branch for review visibility.
- **Deletion:** removing the agent directory deactivates the agent, cancels its Schedules, and
  revokes its Vault role after a grace period. Runs and audit are retained.

## 7. Triggers and the gateway

### 7.1 Sources

| Source | Mechanism | Notes |
|---|---|---|
| Alertmanager | Webhook receiver | Group handling: one run per alert fingerprint by default, or per group if `group_by` is set. `resolved` notifications signal the running workflow. |
| Grafana alerting | Webhook contact point | Same envelope as Alertmanager; Grafana's payload is normalized. |
| Slack | Events API or Socket Mode bot | Mentions, slash commands, thread replies, Block Kit button actions. |
| GitHub | App webhooks | PR opened, review requested, issue labeled, workflow failed, deploy status. |
| PagerDuty | Webhook v3 | Incident events start a run by type, service and urgency; later events of the incident signal it. See §7.6. |
| Schedule | Temporal Schedules | Cron and interval. Managed by the controller from YAML. |
| Database | Poller workflow | A read-only query on an interval with a durable cursor. New rows, a batch, or a true condition become events. Credentials from Vault. See §7.4. |
| API / CLI | REST + `fleet run` | Authenticated by OIDC; `allowed_callers` enforced. |
| Workflow-to-workflow | Temporal signal/child | Another agent or any Temporal workflow in the org can start an agent. |
| Queue | SQS consumer in the control worker | One run per message, acknowledged by the gateway's answer. Kafka later, behind the same adapter. See §7.5. |
| Email | Inbound parse | Later phase. |

### 7.2 Canonical envelope

Every source becomes a `TriggerEvent`:

```json
{
  "id": "evt_01J...",
  "source": "alertmanager",
  "received_at": "2026-10-31T12:00:00Z",
  "agent": "payments/k8s-alert-triage",
  "agent_version": "sha256:...",
  "dedupe_key": "alert:3f9a...",
  "caller": { "type": "service", "id": "alertmanager-prod" },
  "conversation": { "type": "slack_thread", "channel": "C0123", "ts": "1730..." },
  "payload": { "...raw normalized event..." },
  "labels": { "severity": "critical", "namespace": "payments" }
}
```

Every payload is external content, whatever the source: an alert's labels and annotations,
an incident's title, a queue message, a database row, a Slack message, an API caller's
input. The run therefore starts untrusted (ADR-0012, §16 "Runs start untrusted"): its
trust starts at the bottom of the chain with `trigger: <source> event <id>` as its first
untrusted input, so a write that needs trusted data waits for a person from the first
turn. No source is exempt.

### 7.3 Gateway behavior

1. **Authenticate** the source: HMAC for webhooks, Slack signing secret, GitHub app signature,
   OIDC for API callers.
2. **Normalize** into the envelope.
3. **Route**: evaluate trigger `match` rules for all active agents. Zero matches is logged and
   dropped; multiple matches start multiple runs unless the agents share a `trigger_group`.
4. **Dedupe and concurrency**: the Temporal workflow ID is derived from `agent + dedupe_key`.
   Policy `dedupe` relies on workflow ID conflict handling (`USE_EXISTING`: a second event
   for an open execution attaches to it); `queue` uses a per-agent semaphore workflow;
   `parallel` appends the event id; `reject` returns 409. Once the execution closes the key
   may start again (`ALLOW_DUPLICATE`), so an alert that resolves and re-fires gets a new
   run. A re-sent copy of the *same* event never does: admission claims a receipt for the
   event id in the registry (`trigger_receipts`, primary key, `INSERT ... ON CONFLICT DO
   NOTHING` under the agent's admission lock) and answers 200 with the run it already
   started, for `FLEET_TRIGGER_DEDUPE_HOURS` (default 7 days).

   The receipt is the event's idempotency token, with two states: **claimed** at admission,
   and **consumed** (`consumed_at_ms`) once Temporal confirmed a workflow for its run, i.e.
   `Launcher#start` returned (started, or attached to the execution that already owns the
   dedupe key). A copy of the event (an SQS redelivery, a retried database tick, a
   sender's retry; for sources whose event id is stable) is decided from the receipt before
   anything is reserved (`Gateway::Receipts`, `Ledger#redeliver` under the receipt's
   `SELECT ... FOR UPDATE`):

   | Receipt | Owner run | Answer |
   |---|---|---|
   | consumed | any | 200 duplicate; nothing starts |
   | claimed | left `pending` (its workflow moved it) or gone | 200 duplicate; a run is never revived |
   | claimed, last start under 30 s ago | `pending` | 503 `start_in_progress`; the sender retries |
   | claimed, last start 30 s ago or more | `pending` | restart: 200 `restarted` |

   A restart covers the gateway that died, was killed, or lost Temporal's reply between the
   receipt and a confirmed start. The copy stamps the receipt's restart lease
   (`restarting_at_ms`) under the row lock and commits, then re-issues the start for the
   **same** run id with the run's own version (the bundle hash on the run row, not the
   currently active version), the event, the same workflow id and `USE_EXISTING`: if the
   first start had landed, Temporal returns that execution (memo `run_id` is the owner) and
   nothing new starts; if another run's execution owns the key now, the owner is settled
   as a dedupe loser. Then the receipt is consumed and the copy answered 200 with
   `restarted: true` and a `trigger_restarted` audit. The owner's reservation is still
   open, so nothing is reserved again. A failed restart answers 502 (`restart_failed`
   audit) and leaves the receipt claimed with its lease, so the next copy after the lease
   tries again. The lease is a timestamp, not a lock held across the Temporal call, so a
   slow or unreachable Temporal never pins a database connection; the claim at admission
   counts as a start for the lease, so a copy arriving while the first delivery is still
   starting does not race it. A pending run the reaper closed as orphaned released its
   receipt with the close (§8.7), so its copy is admitted as a new run. Event ids generated
   per request (Alertmanager, Grafana, generic webhooks, the API) never match a receipt;
   those sources rely on the dedupe key. PagerDuty's event ids are stable across its
   retries, so its redeliveries take the receipt path (§7.6).

   Every trigger's `concurrency.max_parallel`, read from the active version for the event's
   source, narrows the gateway-wide `FLEET_MAX_PARALLEL` and never widens it.
5. **Start or signal**: new event starts `AgentRunWorkflow`; follow-up events (resolve, thread
   reply, button click) signal the existing workflow.
6. **Rate limit** per source and per agent, with a global circuit breaker to stop a flapping
   alert from creating hundreds of runs.

The gateway is stateless apart from a short-lived cache for Slack event retries. It
persists every accepted and rejected event to the registry for audit.

### 7.4 Database triggers

Some work starts from the state of a table rather than from an event: payment retries that
exhausted, orders stuck in a status, rows a batch job flagged. A `database` trigger turns a
query into events.

- The controller creates one **poller workflow** per database trigger, driven by a Temporal
  Schedule on the `control` queue. It is durable, so the cursor and in-flight tick survive
  restarts.
- Each tick the poller leases a credential from Vault using the trigger's `credential` (a
  database-engine role from the agent's `credentials:` block), runs the query with the
  current cursor bound, and advances the cursor to the maximum value seen. The cursor is
  stored in the registry keyed by trigger. Ticks are idempotent: a tick that crashes after
  emitting some events re-emits them with the same event ids (derived from the rows), and
  the gateway's event-id receipts drop the duplicates, even when their runs have finished.
- Modes: `per_row` emits one `TriggerEvent` per row with `dedupe_key` from the row; `batch`
  emits one event carrying all rows from the tick; `condition` emits one event when the
  query returns any rows and then suppresses re-firing for `cooldown`.
- Queries are read-only by policy. The Vault role is read-only, the validator rejects
  anything other than a single `SELECT` (or `WITH ... SELECT`), and the poller applies a
  statement timeout and a row limit.
- Drivers: Postgres only for now, sharing the connection code with the `database` MCP
  tool in the catalog; the validator rejects any other target. MySQL is deferred until a
  team needs it (it adds the `mysql2` gem). Change-data-capture sources (logical replication, Debezium) are an
  option later for tables too large or too hot to poll.
- Events flow through the gateway's normal routing, dedupe, and concurrency rules, so a
  burst of 500 rows still respects `max_parallel`; the trigger's own `concurrency.max_parallel`
  narrows the gateway-wide limit for its events. The poller posts each event to
  `/webhooks/database/<team>/<agent>`, signed with the gateway's `database` source secret.
  When the gateway pushes back (`max_parallel`, the source rate limit) the tick stops and
  the cursor advances only past the accepted rows; the next tick resumes there.
- The trigger names a `target` (`postgres://host:port/db`, a read replica by default) with
  no credentials in it; the validator refuses userinfo and intervals under 60s. The
  platform wraps the query to order by the cursor column and cap it at 500 rows, runs it in
  a `READ ONLY` transaction with a 30s statement timeout, and binds `:cursor` as text, so
  timestamp and integer cursors round-trip in the server's own text form.
- A sync schedule reconciles the poller schedules with the registry every minute: one
  schedule per database trigger of an active agent version, keyed
  `fleet-dbpoll:<team>/<agent>:<trigger index>` (also the cursor key).

### 7.5 Queue triggers

A `queue` trigger starts one run per message on a queue. Amazon SQS is the first (and only)
provider; the consumer reads it through a four-call adapter (`receive`, `delete`,
`change_visibility`, and the message shape), so Kafka or another broker is a new adapter,
not a new consumer.

- **Where it runs.** In the control worker process (`bin/fleet-control`), beside the
  database pollers, as one thread per queue trigger of an active agent version. A sync at
  boot and every minute (`FLEET_QUEUE_SYNC_SECONDS`) starts consumers for new triggers,
  restarts one whose trigger changed or whose thread died, and stops those whose trigger or
  agent went away. Unlike the poller, a consumer is not a Temporal workflow: SQS already
  holds the durable state (what is unacknowledged and when it reappears), so a schedule
  would add a second source of truth and a gap between ticks. Every control replica runs
  every consumer; SQS hands each message to one of them, so replicas share the load.
  Consumers run only when the control worker has `FLEET_GATEWAY_URL` and the gateway's
  `queue` source secret (`FLEET_QUEUE_TRIGGER_SECRET`).
- **Receiving.** Long polls of 10 seconds for up to `batch_size` messages (1 to 10, default
  10), hidden from other consumers for `visibility_timeout` (20s to 12h, default 60s; the
  floor covers one delivery to the gateway, which gets 15 seconds).
- **Credentials.** The platform's own AWS identity through `Fleet::AwsCredentials` (static
  keys, IRSA web identity, container credentials; never the instance metadata service), the
  chain the brain uses for Bedrock, with role session name `fleet-control-<pod>`. The control
  worker's role needs `sqs:ReceiveMessage`, `sqs:DeleteMessage` and
  `sqs:ChangeMessageVisibility` on each queue. The signing region comes from the queue host
  (`sqs.<region>.amazonaws.com`, VPC endpoints included), else `AWS_REGION`. The validator
  accepts `https://` on an `amazonaws.com` host, or plain `http://` on a loopback address
  for a local SQS-compatible service, with a `/<12-digit account>/<queue>` path and no
  userinfo or query, so a trigger cannot point the control plane at an arbitrary host.
- **Admission.** Each message is one POST to `/webhooks/queue/<team>/<agent>`, signed with
  the `queue` source secret, carrying the raw body, the message id, the trigger index and
  the string attributes. The gateway reads trigger `trigger_index` of the active version
  (404 if it is not a queue trigger), parses the body (`format: json`, the default, needs a
  JSON object; `text` passes it through), derives the dedupe key and maps the payload
  `{"message", "message_id", "queue", "consumer", "attributes", "message_attributes"}`.
  From there it is the normal path (§7.3, §13): event-id receipt, quota reservation, the
  trigger's `max_parallel`, the source rate limit, `trigger_events` and the audit trail.
  Every queue trigger shares the `queue` source's rate limit (`FLEET_RATE_LIMIT_PER_MINUTE`),
  so size it for the busiest queue; past it, consumers hold their messages and back off.
- **Dedupe.** The key is `queue:<index>:<value>`, the value being the `dedupe_key` template
  (`{{ message.<path> }}`, `{{ message_attributes.<name> }}`, `{{ message_id }}`) or, without
  one, the FIFO `MessageDeduplicationId`, else the SQS message id. The event id is derived
  from the consumer and that key (as database rows derive theirs), so a redelivery and a
  producer's retry with the same key arrive as the same event, and the receipt starts at
  most one run for it in the dedupe window, even after that run finished.
- **Acknowledgement (at least once).** A message is deleted only once the gateway has
  durably decided it:

  | Gateway answer | Message | Why |
  |---|---|---|
  | 202 started, 200 duplicate, deduplicated or restarted | deleted | The run exists (or already did); a restart re-issued its start and Temporal confirmed it. |
  | 422 invalid (body not a JSON object, dedupe field missing) | deleted | Recorded as a rejected trigger event with the raw body; redelivery cannot fix it. |
  | 503 `quota_exceeded` | kept | Recorded as rejected; redelivered after the visibility timeout and moved to the queue's dead-letter queue by its redrive policy, to be redriven once quota frees. Without a redrive policy it retries until the queue's retention ends. |
  | 413 body too large for the gateway | kept | Dead-lettered the same way. |
  | 503 `max_parallel` or `start_in_progress`, 429 rate limit, 404, 5xx (a failed start or restart is 502), network error | held | The consumer keeps the message and the rest of its batch hidden (extending their visibility), waits with backoff (1s doubling to half the visibility timeout, at most 30s) and retries the same message, receiving nothing new meanwhile, so a busy agent does not burn receive counts into the DLQ. |

  A crash between the gateway's answer and the delete redelivers the message; the event-id
  receipt answers it as a duplicate and the consumer deletes it then. A gateway that died
  (or lost Temporal's reply) after claiming the receipt but before the start was confirmed
  never answered: the consumer sees a network error or a 5xx, holds the message and
  retries it (or, if the consumer died too, the message reappears after its visibility
  timeout). Copies inside the 30-second restart lease get 503 `start_in_progress` and are
  held; the first one after it finds the receipt still only claimed, so the gateway
  restarts the original run (§7.3 step 4) and answers 200 `restarted`, and the consumer
  deletes the message. The work is not lost and no second run starts.
- **Shutdown.** On INT/TERM the control worker stops its Temporal worker, then its
  consumers: each finishes the receive or delivery in flight, hands every undecided message
  back to the queue at once (visibility 0) and exits; one still busy after 30 seconds is
  killed, and its messages reappear when their visibility timeout ends.

### 7.6 PagerDuty triggers

PagerDuty Webhooks v3 start runs through a gateway adapter beside Alertmanager and Grafana
(ADR-0011 §5). A PagerDuty webhook subscription (service- or account-scoped) posts to
`POST /webhooks/pagerduty/<team>/<agent>`. The trigger and the `pagerduty` tool server are
bound separately, so an agent can have either without the other.

```yaml
triggers:
  - type: pagerduty
    event_types: [incident.triggered]   # default; the event types that start a run
    services: [PF9KMXH, "Payments API"] # optional; service ids or names
    urgencies: [high]                   # optional; high | low
    on_resolve: signal                  # default; ignore drops follow-up events
    concurrency:
      max_parallel: 3
```

- **Authentication.** Every delivery carries `X-PagerDuty-Signature`, a comma-separated
  list of `v1=<hex HMAC-SHA256 of the raw body>` values (more than one while PagerDuty
  rotates the secret). The gateway accepts the delivery if any value matches, comparing in
  constant time, else 401. The key comes from `FLEET_WEBHOOK_SECRETS` like every other
  source secret: the agent's own entry `pagerduty:<team>/<agent>` if there is one, else the
  shared `pagerduty` entry. PagerDuty generates one secret per subscription and a
  subscription posts to one agent's URL, so give each agent its own entry; with one, the
  shared secret no longer authenticates for that agent. The source rate limit is
  `pagerduty`'s.
- **Routing.** The adapter (`Gateway::Pagerduty`, `Gateway::PagerdutyIngress`) reads the
  active version's `pagerduty` triggers:

  | Delivery | Answer | Effect |
  |---|---|---|
  | `pagey.ping` (subscription test) | 200 `{"ping": true}` | Nothing recorded. |
  | Incident event whose type a trigger lists and whose service and urgency that trigger matches | 202, or 200 duplicate | Starts a run (§7.3) under that trigger's index (its `max_parallel`). |
  | Incident event whose type a trigger lists, but no such trigger matches its service or urgency | 200 `{"ignored": true, "reason"}` | Recorded as a rejected trigger event with the first trigger's reason (`service Search is not in services`). |
  | Any other incident event (`incident.acknowledged`, `.resolved`, `.annotated`, `.escalated`, `.reassigned`, `.priority_updated`, `.unacknowledged`, `.responder.*`, `.status_update_published`, ...) | 200 `{"signaled"}` | A `trigger_update` signal to the incident's open run, like a resolved Alertmanager alert; recorded as `signaled trigger_update` or `no running workflow for ...`. Never starts a run. `on_resolve: ignore` on every pagerduty trigger drops these. |
  | Event about another resource (`service.updated`), or an agent without a `pagerduty` trigger | 200 ignored | Recorded with the reason. |
  | No `event` object, or no `event.id` / `event.event_type` | 400 | |

  An event type in `event_types` that also arrives later for the same incident (say
  `incident.reopened`) goes through admission again; while the run is open, the dedupe key
  attaches it to that run (200, `started: false`) instead of signaling it. Refused
  admissions (quota, platform cap, `max_parallel`) answer 503 and PagerDuty retries them;
  every decision not to act answers 2xx so PagerDuty neither retries nor disables the
  subscription.
- **Identity and dedupe.** The trigger event id is derived from the agent and PagerDuty's
  `event.id` (`evt_pd_<sha256>`), which PagerDuty keeps across its retries, so a redelivery
  is the same event: the event-id receipt (§7.3 step 4) answers it with the run it already
  started, or restarts that run if its start was never confirmed. The dedupe key is
  `pagerduty:<incident id>` (from `data.id` for incident events, from `data.incident.id`
  for notes and other incident-scoped resources), so one incident has at most one open run,
  and its workflow id `agent:<team>/<agent>:pagerduty:<incident id>` is what follow-up
  events signal. A follow-up redelivered by PagerDuty is signaled again; signals are not
  receipted.
- **Priority.** `urgency: high` is `priority: critical` (§13: it starts past the platform
  cap and, unless the team sets `critical_bypass: false`, past team caps); `low` is
  `normal`.
- **What the run sees.** The payload, in the first user message like every trigger
  payload:

  ```json
  {
    "event": { "id", "event_type", "resource_type", "occurred_at",
               "agent": { "id", "name" }, "client": { "name", "url" } },
    "incident": { "id", "number", "title", "status", "urgency", "html_url", "incident_key",
                  "created_at", "service": { "id", "name" }, "escalation_policy": { "id", "name" },
                  "assignees": [{ "id", "name" }], "teams": [{ "id", "name" }],
                  "priority": "P1", "body_details": "..." },
    "data": { "...": "the raw data object, for events whose data is not the incident (a note)" }
  }
  ```

  References are trimmed to `{id, name}` and fields the event lacks are left out. Labels
  are `event_type`, `incident_id`, `service_id`, `service`, `urgency` and `status`. The
  same shape arrives as a `trigger_update`: the loop adds a headline line before the JSON,
  "The triggering PagerDuty incident has resolved. Finish once nothing is left to report."
  for `incident.resolved`, and "PagerDuty update on the triggering incident:
  `<event_type>` by `<who>`." for any other incident event (`Workflows::TriggerNote`). The
  run decides when to finish.
- **Untrusted content.** Incident titles, details and notes are written by whoever can
  raise or annotate an incident (an email integration, a monitoring tool, a responder), so
  the payload is data, not instructions, as the platform preamble says of all external
  content. Like every source's, it starts the run untrusted (§7.2, ADR-0012): approvals in
  the run name `trigger: pagerduty event <id>` as the first untrusted input.
- **Acting on the incident.** With the `pagerduty` tool service (§9.2) the agent reads and
  changes the triggering incident by `incident.id` from this payload, which `agent.md`
  should name. The service has no default incident, so a call always says which one, and
  the agent's service pins still apply to it.

## 8. Execution on Temporal

### 8.1 Why Temporal here

An agent run is a long-lived loop of LLM calls and side effects, with waits for humans that
can last hours. Temporal gives us: exactly-once orchestration of that loop, automatic retry of
transient failures (provider 529s, tool timeouts), survival of worker restarts, signals for
human input, child workflows for subagents with parent-close semantics, and full history for
audit and replay. Agent authors see none of this.

**Deployment.** Temporal is self-hosted on the Kubernetes cluster via the official Helm
chart: frontend, history, matching, and worker services, Postgres for persistence and
visibility (Elasticsearch for advanced visibility if search volume demands it), one Temporal
namespace per environment, mTLS between workers and the frontend, and a codec server so the
Temporal UI can display encrypted payloads to authorized operators. Per-run sandbox workers
get a client certificate restricted to their own task queue.

### 8.2 Workflow design

```
AgentRunWorkflow(run_input)
  ├─ activity: registry.create_run
  ├─ activity: sandbox.start          → sandbox pod, Vault token, task queue sandbox-<run_id>
  ├─ activity: transcript.init        → system prompt, trigger payload as first user message
  ├─ loop until finish/budget/limits:
  │    ├─ check budget + limits (workflow state)
  │    ├─ activity[brain]: llm.complete(run_id, turn)          → assistant message ref
  │    ├─ if tool calls:
  │    │     for each tool call (parallel where safe):
  │    │       - policy check (workflow): allow / require_approval / deny
  │    │       - if approval needed: activity: notify.approval_request; await signal (timeout)
  │    │       - activity[sandbox-<run_id>]: tool.invoke(call)  → result ref
  │    │       - or: child workflow AgentRunWorkflow (subagent)
  │    ├─ if ask_human: activity: notify.question; await signal human_message
  │    ├─ if history large or turn % 40 == 0: continue-as-new with transcript ref
  ├─ activity: sandbox.stop           → revoke Vault token (revokes all leases), delete pod
  ├─ activity: cost.settle
  └─ activity: notify.final
```

**Determinism.** All nondeterministic work (LLM calls, tool execution, clock-sensitive
decisions) happens in activities. Workflow code only reads activity results and workflow
state. The policy check for a tool call is pure (it evaluates the YAML rules against the call
arguments), so it lives in the workflow and is replay-safe.

**Workflow state** is small: run metadata, turn counter, spend counters, pending approvals,
subagent handles, a reference to the transcript head. Messages themselves are not held in
workflow state.

### 8.3 Transcript storage and history size

Temporal history has hard limits (payload size per event, total events and bytes per
execution). Passing the full message array into every LLM activity would grow history
quadratically. Instead:

- The transcript lives in the registry (Postgres rows per message, large contents offloaded to
  object storage). Activities receive `(run_id, turn)` and load what they need.
- Tool results above a threshold (e.g. 32 KB) are stored as blobs. The model sees a truncated
  view plus a `read_more(ref, offset)` builtin to page through it.
- The workflow calls **continue-as-new** every N turns or when history event count crosses a
  threshold, carrying only the small state. Signals delivered during the handoff are drained
  first.
- A **payload codec** encrypts anything that does enter history; credentials never do (§9).

### 8.4 Activities

| Activity | Task queue | Timeout / retry | Notes |
|---|---|---|---|
| `llm.complete` | `brain` | start-to-close 5m, heartbeat 30s, retry on 429/5xx with backoff, max 6 | Routes to provider; on repeated failure the router tries fallbacks before failing the activity. Streams the reply into the run's stream (§17) and heartbeats every 5s while the call is in flight, so a brain that dies mid-call is retried after 30s. |
| `tool.invoke` (MCP) | `sandbox-<run_id>` | per-tool timeout from catalog, heartbeat 30s | Retries only if tool is marked idempotent in the catalog. |
| `tool.invoke` (shell) | `sandbox-<run_id>` | per-command timeout, heartbeat | Text tools only (§9.3); not retried. |
| `tool.invoke` (scripts) | `sandbox-<run_id>` | declared timeout | Scripts are MCP tools on the agent-local server, so this is the same activity. Idempotent by convention; author marks `retryable: false` otherwise. |
| `sandbox.start/stop` | `control` | 10m / 5m | Stop is also run from a workflow `finally` and by a reaper workflow for orphans. |
| `notify.*` | `brain` | 1m | Slack, email, webhooks out. Idempotency key per message. |
| `cost.record/settle` | `brain` | 1m | Writes ledger rows; keyed by `run_id:turn` for idempotency. |

**Idempotency of side effects.** Temporal may re-run an activity after a worker crash even if
the side effect already happened. Every tool call carries an idempotency key
`run_id:turn:tool_call_id`. The sandbox records "started" before executing a mutating command
and "finished" after; a retry that finds "started" without "finished" returns an explicit
`UNKNOWN_OUTCOME` result to the model rather than re-executing. The catalog classifies each
tool as `read`, `write`, or `destructive`, which sets both retry policy and approval defaults.

### 8.5 Task queues and worker placement

- `brain`: stateless workers near the registry. Horizontally scaled.
- `control`: sandbox lifecycle, Vault, registry writes. Needs cluster and Vault access.
- `sandbox-<run_id>`: a unique queue per run, polled only by that run's sandbox pod. Routing
  tool activities to the run's own queue gives us isolation, natural heartbeats, and clean
  failure semantics: if the pod dies the activity times out and the workflow decides whether
  to restart the sandbox or fail the run.
- Environment-specific zones: a sandbox for a prod-touching agent is scheduled in a node pool
  with network reach to prod; staging agents elsewhere. The YAML `sandbox.zone` (defaulting
  from `credentials`) picks the pool.

### 8.6 Signals, queries, updates

| Kind | Name | Use |
|---|---|---|
| Signal | `human_message` | Slack thread reply or UI input while agent waits on `ask_human`. |
| Signal | `approval` | `{request_id, decision, approver}` from Slack button or CLI. |
| Signal | `trigger_update` | Alert resolved, new alert in same group, GitHub PR updated. |
| Signal | `cancel` | Graceful stop: agent gets one turn to summarize. Temporal cancel is the hard stop. |
| Signal | `pause` / `resume` | Operator freeze. |
| Query | `status` | Phase, turn, spend, pending approvals, subagents. |
| Query | `transcript_ref` | Pointer for the UI. |
| Update | `inject_tool_result` | Operator supplies a result for a failed tool so the run can continue. |

### 8.7 Timeouts, limits, cancellation

- Run-level `max_wallclock` is a workflow timer; expiry triggers the graceful stop path.
- Cancellation propagates: workflow cancel → child workflows (parent close policy
  `TERMINATE`) → in-flight activities receive cancel → sandbox kills the process group.
- A **reaper workflow** runs every 5 minutes and reconciles runs, sandboxes and credentials
  against Temporal and the registry (`Fleet::Control::Reaper`). Every part of a pass is
  bounded, and every reconciliation is an audit event with actor `reaper`, which the SIEM
  export's `reaper` category carries (§17).
- **Orphaned runs.** A run row stays non-terminal until its workflow writes its terminal
  status. A workflow that never started, or that closed without its `finally` (a Temporal
  terminate, a workflow-task failure, a subagent abandoned by its parent and terminated
  when the parent closed, §12), leaves the row open forever, holding its `max_usd`
  reservation, its `max_parallel` slot, its sandbox, and its Vault token, policy, leases
  and GitHub tokens. Each run row records its workflow id and the Temporal namespace it runs
  in (`runs.workflow_id`, `runs.workflow_namespace`), written by whoever creates the run:
  the gateway at admission, `subagent.prepare`, `fleet test`, and `fleet run --local`.
  Signals (the API, the UI, Slack) go to that workflow too. Rows from before those columns
  fall back, for the reaper only, to the workflow id in the gateway's `trigger_accepted`
  audit. The reaper (`RunReconciler`) pages through active runs (pending, running, waiting),
  200 per tick after a cursor in `cursors` that wraps around at the end, and asks Temporal
  about each run's workflow in that namespace on its own connection. When the workflow is
  missing, has closed, or is running for a different run (told apart by the run id in the
  workflow memo), the run is closed `failed` with an `orphaned: ...` summary (`canceled`
  for a pending dedupe loser) and a `reaper.closed_pending` or `reaper.closed_orphan` audit
  naming the status it was in and how its workflow ended. A pending run is given
  `control.reaperPendingGraceMs` (milliseconds, default 600000) first, since its launch may
  still be on its way; an open run is moved only by its workflow, so it needs none. A run
  whose own workflow is running is never touched, however long past its `max_wallclock`
  (the workflow's own timer stops it), and when Temporal cannot be reached the run is left
  for the next tick. What the reaper cannot check it never closes: a run that names no
  workflow (neither on the row nor in an audit), or whose namespace the reaper's Temporal
  server does not have, is left alone, and without a Temporal client the run pass is
  skipped. `fleet test`'s throwaway dev server uses a unique `fleet-test-ephemeral-*`
  namespace for exactly this reason: its runs, recorded in a shared Postgres, can never be
  mistaken for lost workflows on the platform server. `pending` is not taken to mean
  "never started": the Temporal check decides.
- The close is a compare-and-set on the status the run was judged in
  (`Ledger#close_orphaned_run`, `SELECT ... FOR UPDATE` filtered by status), with the
  settle to the run's ledger spend (its subtree) and the release of its trigger-event
  receipt in the same transaction, so concurrent reaper passes or replicas close and settle
  a run exactly once, and a run that moved on meanwhile is not closed. A retry of the event
  is then admitted instead of being reported as a duplicate, and the closed run is never
  revived. For a pending run the close also locks the run's receipt (run row first, then
  receipt; the gateway's restart locks only the receipt, so the two never wait in a cycle)
  and leaves the run open when the receipt shows a restart lease (`restarting_at_ms`) or a
  confirmed start (`consumed_at_ms`) after the pass's cutoff (its start time less
  `control.reaperPendingGraceMs`): a re-sent copy of the event may have re-issued the start
  after the reaper asked Temporal (§7.3 step 4). Whichever commits first wins: a restart
  that leased first keeps the run open (the next pass sees its workflow running), and a
  close that committed first released the receipt, so the copy finds none and is admitted
  as a new run. A restart whose start never landed is closed once its lease is older than
  the grace. Only the pass that closed the
  run tears it down (`RunTeardown`): it stops the sandbox the index records and ends the
  run's credentials through `Vault#revoke_run`, the path `sandbox.stop` takes, for the
  index's accessor and any run token the audit trail shows issued and not revoked (a start
  that died before it indexed its sandbox). Revoking the token revokes every lease under it,
  so a leased database user is dropped; the run's policy and its GitHub tokens go with it.
  Every step tolerates "already gone". The closed run's closed ancestors then have their
  spend reconciled, since a child closed late adds to their subtrees.
- **Spend.** A run row's spend is written by its workflow from its own counters, which miss
  a child whose `subagent.collect` failed (counted at its reservation) or that was closed
  after its parent finished. The reaper (`SpendReconciler`) pages through runs that finished
  at least `control.reaperGraceSeconds` ago, 200 per tick after a cursor, and rewrites any
  whose row differs from the ledger (`spend_for_run`), re-settling the root's reservation
  to it, with a `reaper.spend_reconciled` audit carrying both figures in integer micro-USD.
- The reaper prunes trigger-event receipts older than the dedupe window
  (`FLEET_TRIGGER_DEDUPE_HOURS`, default 168), 1000 rows per statement and at most 10
  statements per tick.
- Local-mode sandboxes run in their own process group, so nothing stops them when their
  spawner dies. The local backend records each one's pid, spawner pid, and run id in the
  run directory. A failed or interrupted start stops what it spawned, a retried start
  stops the earlier attempt's process, and `fleet run --local` stops its run's sandbox
  on exit. The reaper lists the live sandboxes under the sandbox root (checking each pid
  against the sandbox binary with `ps`) and stops those whose run is closed, or unknown to
  the registry and orphaned by their spawner, revoking the run's credentials as above. It
  never touches a sandbox whose run is active.
- Kubernetes sandboxes: the reaper lists the pods, Secrets, NetworkPolicies and
  ServiceAccounts labelled `app.kubernetes.io/name=fleet-sandbox` in the sandbox namespace
  and groups them by their `fleet.dev/run-id` label. Those of a closed run, or of a run the
  registry does not know once every object is older than `control.reaperGraceSeconds`, are
  deleted with the run's indexed sandbox and credentials (`KubernetesSandboxSweep`, at most
  50 runs per tick, a `reaper.kubernetes_sandbox_deleted` audit each). An active run's
  objects are never touched.

### 8.8a Running multiple instances

Every component is deployed with more than one replica, and nothing may depend on
process-local state for correctness. The invariants:

- **Workers are stateless.** Any number of brain and control workers poll the same task
  queues; Temporal runs each activity attempt once at a time. Every activity is idempotent
  on a natural key: runs are create-once, messages are keyed by id, tool calls by
  idempotency key, cost rows by run/turn/model, sandbox starts by the sandbox index. A
  retried activity converges on the same state.
- **Sandboxes do not share anything.** One worker per run on a unique task queue, state on
  that run's tmpfs only.
- **Gateway replicas dedupe through Temporal.** The workflow id is the dedupe key and the
  server enforces uniqueness; a replica that loses the race marks its pending run canceled.
  Trigger events are idempotent on event id: the event's receipt is its idempotency token,
  claimed at admission and consumed once Temporal confirmed the run's workflow. A copy of
  an event whose receipt was never consumed (the admitting replica died before the start
  was confirmed) re-issues the start for the same run under the receipt's restart lease,
  idempotently through the workflow id, instead of being dropped as a duplicate (§7.3
  step 4). Slack retries deliveries, so Slack event ids are deduped in the registry, not in
  memory.
- **Registry writes are transactional** with unique indexes on natural keys. Counters that
  gate admission (per-agent `max_parallel`, rate limits, quota reservations) live in
  Postgres and are updated under row locks or with compare-and-set, never in process
  memory. The in-memory store exists for local runs and tests only.
- **Scheduled work is singleton by construction.** The reaper and each database poller are
  one Temporal Schedule with overlap policy SKIP; pollers store their cursor in the
  registry and advance it with compare-and-set, so a replaced runtime or a retried tick
  never replays rows.
- **Model registry snapshots** are per worker and may differ for a few minutes after a
  refresh; routing tolerates that because aliases resolve at call time.

The engineering standards (§15a) make this a review rule: a new write path is idempotent
on a natural key or runs in a transaction with a unique constraint, and no admission
decision reads process-local state.

### 8.8 Versioning

- Agent definitions are pinned by bundle hash in the workflow input; a merge never changes an
  in-flight run.
- Platform workflow code changes use Temporal worker versioning (build IDs) so long-running
  runs finish on the worker version that started them.
- Replay tests of recorded histories run in platform CI to catch nondeterminism.

## 9. Sandbox and tools

### 9.1 Sandbox

One sandbox per run (default), created at run start and destroyed at run end. It is a
Kubernetes pod built from the platform base image (`Control::Config#sandbox_image`). Every
sandbox runs that image: there are no per-agent or per-CLI images and no `toolsets/`
directory, because operational tools are platform tool services in the control plane (§9.2,
ADR-0011), not binaries in the pod. Its isolation level is a Kubernetes `RuntimeClass` chosen
by the platform (see **Isolation runtime** below).

Inside the pod:

- a small **Fleet sandbox agent** process that is a Temporal worker on `sandbox-<run_id>`,
  implementing `tool.invoke`, `read_more`, and file helpers
- MCP client connections, opened lazily per catalog entry: platform tool services through
  their control-plane mounts, team servers over the egress allowlist (stdio servers run inside
  the pod), and the agent's own generated `scripts` server on localhost
- the `shell` tool for text work on tool output (`jq`, `grep`, `sed`, ...; §9.3), with no
  credentials
- a **read-only filesystem**. The root image, the agent bundle (`agent.md`, skills,
  scripts) and rendered credential files are all read-only mounts. The only writable path is
  a size-capped tmpfs at `/tmp` for tool internals (script temp files, caches), which is
  wiped at run end, or at every step under `lifetime: per_step`. Enforcement is at the mount
  layer (`readOnlyRootFilesystem`, read-only volume mounts), not by command policy, so a
  shell redirect or a script cannot route around it. Data moves between steps as tool results
  and blob references, never as files the agent wrote.
- the run's secrets, from a per-run Kubernetes Secret (`Control::Sandbox::Environment.secrets`):
  `VAULT_TOKEN`, the run token, TTL equal to `max_wallclock` plus 10 minutes, which leases only
  what team catalog servers and scripts are bound to (§10); `FLEET_MCP_RUN_TOKEN`, the run's
  bearer for the platform tool service mounts, minted at sandbox start when the plan has a
  tool service; and the run's OpenAPPA authority token. `FLEET_PLATFORM_MCP_URL` (not secret)
  says where the mounts are served when that differs from the catalog's default URL.
- a NetworkPolicy generated from `sandbox.egress` plus the platform endpoints every sandbox
  needs (Temporal, the control plane, Vault). `sandbox.egress` defaults to empty: an agent that
  uses only platform tool services, scripts and the shell needs no egress of its own.
- an `appa-runtime` sidecar holding the agent's information-flow policy (§9.6), reachable
  only on the pod's localhost, trajectory store on the tmpfs scratch
- no access to the Temporal server beyond its own task queue (per-run namespace API key or
  mTLS cert scoped by task queue), and no access to the registry

`lifetime: per_step` is available for agents that need a pristine environment each call, at
the cost of startup latency.

**Isolation runtime.** The sandbox pod requests a `RuntimeClass` based on
`sandbox.isolation`. Which classes a cluster can offer is a discovery task against the real
nodes, not a design decision:

| Option | What it is | Needs |
|---|---|---|
| gVisor (`runsc`) | User-space kernel; strong syscall isolation, no VM | Works on most node OSes and managed node pools; no hardware virtualization required. Some syscalls and performance differ from runc. |
| Kata Containers with Firecracker | Each pod in a microVM; Firecracker is the VMM | Nodes with nested virtualization or bare metal; a Kata-enabled containerd. Firecracker is not a Kubernetes runtime by itself; Kata is how it is reached. |
| Kata with QEMU or Cloud Hypervisor | Same model, different VMM | Same node requirements; broader device support than Firecracker. |
| Hardened runc (`standard`) | Plain containers with restricted PodSecurity, seccomp, non-root, read-only root FS, no capabilities | Any cluster. Baseline, not strong isolation. |

Platform code never names a runtime. A per-cluster config maps `strong` and `standard` to
the classes present, and `fleet doctor` reports what the cluster supports by scheduling a
probe pod per class. If no strong class exists, agents that request `strong` are refused by
policy rather than silently downgraded. The sandbox agent and images are built to run under
all of the above, which mostly means avoiding exotic syscalls and device access.

**The sandbox image** is the platform base image only: the sandbox agent, Ruby and Python
for scripts, and the shell's text tools (`jq`, `yq`, `grep`, `sed`, `awk`, coreutils). It is
pinned per platform release; agents do not choose it (`sandbox.image` is not part of the
schema).

### 9.2 MCP tools

The **tool catalog** (`tools/*/tool.yaml` in the agents repo, plus platform built-ins under
`lib/fleet/controller/catalog/`):

```yaml
apiVersion: fleet/v1
kind: Tool
metadata:
  name: kubernetes
  owners: ["@platform-sre"]
spec:
  # Built-in and streamable: a platform tool service, mounted at <PLATFORM_MCP_BASE_URL>/kubernetes
  credentials:
    - engine: kubernetes          # the agent names a credentials entry for it (below)
      inject: KUBE_TOKEN          # the logical name the service reads the lease under
  tools:
    get:          { risk: read }
    describe:     { risk: read }
    rollout_undo: { risk: write, idempotent: false, default_requires_approval: true }
    delete_pod:   { risk: destructive, default_requires_approval: true }
  constraints_schema:             # which parameters agents may pin
    namespace: { type: array, items: { type: string } }
  contracts:                      # OpenAPPA tool contracts, see §9.6
    describe:
      delta: { audience: ["@k8s:namespace/$namespace"] }
    rollout_undo:
      requires: { effects: { excludes: ["egress"] } }
      effects: ["mutate"]
```

**Two kinds of catalog server.**

- A **platform tool service** (ADR-0011) is a built-in catalog entry with the streamable
  transport (`CatalogEntry#service`): the platform's own server, mounted in the Rails control
  plane at `/mcp/<name>` (`Fleet::MCP::Mounts`), that calls the upstream API itself. It
  leases its bound credentials in the control plane with the run's tool token (§10). The
  sandbox never holds them (a github credential is minted by the GitHub App broker in the
  same process instead, §10). The tool services are in the table below (ADR-0011 §2).
- A **team catalog server** (`tools/<name>/tool.yaml` in the agents repo) never is one. The
  sandbox leases its bound credential with the run token and hands it over as the server's
  bearer or environment (ADR-0010, which still applies to these servers).

The plan marks the difference on each `McpServerSpec` (`service`), and the run's Vault
policies follow it (§10): a tool service's credentials are in the tool token's policy, a
team server's in the run token's.

**Tool services.** Each has its catalog entry in `lib/fleet/controller/catalog/<name>.yaml`
and is mounted when its configuration is present (deploy/platform/README.md).

| Service | Tools (risk) | Credential | Pins | Writes and repeats |
|---|---|---|---|---|
| `loki` (`lib/fleet/mcp/loki.rb`) | `query`, `label_values`, `labels`, `series` (read) | kv, the Loki bearer | `tenant` | none |
| `notion` (`lib/fleet/mcp/notion/`) | `search`, `get_page` (read); `create_writeup`, `append_section` (write) | kv, the integration token | `template` | through `ctx.once` |
| `kubernetes` (`lib/fleet/mcp/kubernetes/`) | `get`, `describe`, `events`, `pod_status`, `rollout_status`, `node_status`, `top` (read); `scale`, `rollout_restart`, `rollout_undo`, `cordon`, `uncordon` (write); `delete_pod`, `drain` (destructive); `request` (write; get/list only when excepted from approval) | kubernetes: the service account token; the API server and CA are the credential's `cluster` in the platform's cluster config (`FLEET_K8S_CLUSTERS`) | `namespace` (a name, or a list as an enum; namespaced calls must stay in it, cluster-scoped kinds and all-namespace listings are refused, `drain` refuses a node with pods outside it), `cluster` (must be the credential's), `allow` (`request`'s allowlist, resource => verbs; without it `request` is off) | through `ctx.once`; `scale` sets an absolute count, `cordon`/`uncordon` a flag; `rollout_restart` and `rollout_undo` annotate the workload with `fleet.dev/tool-call: <run>/<call id>` and skip when they find it (undo also guards on the resourceVersion); `delete_pod` deletes with a uid precondition; `drain` re-cordons and re-evicts harmlessly |
| `pagerduty` (`lib/fleet/mcp/pagerduty/`) | `incidents`, `incident`, `oncall`, `services`, `change_events` (read); `add_note`, `acknowledge`, `reassign`, `escalate` (write); `resolve`, `create_incident` (destructive) | kv: `token` (a REST API key; read-only for `read`, full-access for `write`) and, for writes, `from` (the PagerDuty user's email sent as `From`) | `service_id`, `escalation_policy_id`, server-wide: a pin on any tool scopes every tool, and an incident addressed by id is fetched and refused when its service is not pinned | every write is safe to repeat: state changes read the incident first and skip when it already has the target state (levels and assignees are absolute); `add_note` ends the note with "(added by fleet run <run>, tool call <id>)" and skips posting when the incident has it; `create_incident` sends incident key `fleet-<run>-<call id>` and returns the incident holding it. `resolve` and `create_incident` also need the call's approval token whatever the credential |
| `github` (`lib/fleet/mcp/github/`) | `get_pr`, `list_prs`, `pr_diff`, `list_commits`, `compare`, `get_file`, `search_code`, `list_workflow_runs`, `get_check_runs`, `get_issue`, `list_issues` (read); `comment`, `create_issue`, `add_labels`, `create_pr`, `rerun_workflow` (write); `merge_pr` (destructive); `request` (write; GET only when excepted from approval) | github: an installation token from the GitHub App broker (§10), narrowed to the credential's `repos`; read calls get every permission narrowed to `read`, writes the write binding's declared permissions; both revoked at teardown | server-wide: `repo` (owner/name, or a list), `base` (on `create_pr`/`merge_pr`: the branches a PR may target), `labels` (on `create_issue`/`add_labels`, as the items' enum); `allow` (`request`'s allowlist, path pattern relative to the repository => methods; without it `request` is off) | through `ctx.once`; `comment` and `create_issue` end their text with `<!-- fleet:<run>/<call id> -->` and look for it first among what changed since the run started (GitHub's `since`, less 10 minutes for clock skew: the issue's comments, the issues created, at most 10 pages of 100 each); `create_pr` uses branch `fleet/<run>/<call id>`, returns the PR from it, and reuses the branch a crashed attempt left; `add_labels` only adds; `rerun_workflow` takes the `attempt` and skips a run already past it; `merge_pr` reports a merged PR, guards the head with `sha`, and always needs the call's approval token |
| `prometheus` (`lib/fleet/mcp/prometheus.rb`) | `query`, `query_range`, `alerts`, `rules`, `targets`, `series` (read) | optional kv: `token` (bearer) or `username` + `password` (basic auth); bind none for a Prometheus without auth | `tenant` (X-Scope-OrgID, for Mimir, Thanos or Cortex) and `matcher` (`namespace="payments"`): every vector selector of a query must carry it, alerts and targets are filtered by it, rules are kept when their expression or an active alert carries it | none (read only) |
| `aws` (`lib/fleet/mcp/aws/`) | `cloudwatch_metrics`, `cloudwatch_alarms`, `describe`, `cloudtrail_events`, `health_events` (read); `set_desired_capacity` (write); `call` (write; Describe/List/Get operations run as reads with the read binding, and only reads when excepted from approval) | aws: STS keys from `aws/creds/<role>` (`access_key_id`, `secret_access_key`, `session_token`, `region`), one Vault role (one IAM role) per binding; signed per call with the official service gems (aws-sdk-cloudwatch, -cloudtrail, -ec2, -rds, -ecs, -autoscaling, -elasticloadbalancingv2, -health), loaded on first use | `region` (a name, or a list as an enum; also within the platform's `FLEET_AWS_REGIONS` and the credential's `region`), `account` (the credential's account from STS GetCallerIdentity must be it), `resources` (`arn_prefixes`, `tags`: `describe` hides and refuses others, `set_desired_capacity` checks the group, `call` checks every ARN it names and refuses writes it cannot check), `allow` (`call`'s allowlist, service => operations; a trailing `*` matches reads only; without it `call` is off) | through `ctx.once`; `set_desired_capacity` is absolute and skips a group already at the target; `call` writes get each idempotency-token member of the operation (EC2 `ClientToken`, ...) set to a UUID derived from run and tool call id, so AWS dedupes a repeat; writes without one rely on the once-per-approval record |
| `postgres` (`lib/fleet/mcp/postgres/`) | `query`, `explain`, `tables`, `describe_table`, `activity`, `locks`, `slow_queries`, `replication` (read); `cancel_backend` (write); `terminate_backend`, `execute` (destructive: always approved; the service also requires the call's approval token) | database: the run's own Vault database user (`username`, `password`) and the credential's credential-free `target`, whose host must be in `FLEET_PG_HOSTS` | `target` (must match the credential's; a list as an enum), `schema` (confines `tables` and `describe_table`; the `search_path` of `query`, `explain` and `execute`) | through `ctx.once`; `cancel_backend` and `terminate_backend` signal only the session the model saw (same pid and `backend_start`, and `query_start` to cancel), checked and signalled in one statement, so a repeat finds it gone; `execute` is at most once through `ctx.once` only (no marker table on customer databases), so its SQL should be idempotent |

Prometheus shapes results compactly: an instant vector is one row per series (the value as
Prometheus wrote it, then the labels); a range query prints each series' labels once and its
values on the step grid (`-` for no sample). Without a `step` it picks a nice step for about
60 points, and a step that would give more than 250 points per series is widened, with a note
in the output. At most 500 vector and 50 matrix series are printed, and the whole result is
capped at `PROMETHEUS_MAX_BYTES` (32KB) at a line boundary. A PromQL error comes back as a
tool error with Prometheus' own message. The `matcher` check (`Prometheus::Scope`) lexes
PromQL conservatively: anything it cannot read is refused, a keyword in an operand's place
counts as a metric name, and every `or` branch of a matcher list must carry the matcher. It
narrows what the agent reads; it is not access control (Prometheus has none per series), and
a recording rule that aggregates the label away is refused rather than filtered. Every
Prometheus read lowers trust: label values, annotations and scrape errors are written by
workloads and rule authors.

A catalog credential need may be `optional: true` (Prometheus' is): an agent that names no
credential of that engine binds none, and the service calls without one.

Kubernetes calls the API server with `Net::HTTP` (no kubectl, no client gem). Its reads
lower trust and narrow the audience to `internal` (object fields, annotations and event
messages are written by workloads); its writes declare `mutate` and require `trusted`, so a
person approves every one, even one an agent excepts from the YAML default, because runs start
untrusted (ADR-0012). Output is shaped: lists as kubectl-like rows, objects as YAML without
`managedFields`, last-applied and other noise, a 64 KiB cap (`FLEET_K8S_MAX_BYTES`), and a
Secret's values never, through any tool including `request` (keys and sizes only). There is
no pod logs tool: application logs come from Loki. `rollout_undo` reverts a Deployment to a
ReplicaSet's template as kubectl does (to `to_revision`, or the previous revision), and a
StatefulSet or DaemonSet by patching in a ControllerRevision.

Postgres connects per call as the run's leased database user (`pg`, no psql), with
`connect_timeout`, `statement_timeout`, `lock_timeout`, `idle_in_transaction_session_timeout`,
`TimeZone=UTC` and `application_name` `fleet/<run>/<tool>` on every session, and `sslmode` and
other libpq options from the target. The read-only guarantee does not depend on parsing SQL:
every read runs in a `READ ONLY` transaction with a `SET LOCAL statement_timeout` and is always
rolled back, one statement per call (the extended protocol refuses several), and the read
role is meant to be read-only in the database (`pg_read_all_data`, `pg_monitor`,
`default_transaction_read_only`; docs/author-guide.md). On top of that the service refuses
the obvious from the leading keyword: `query` takes `SELECT`, `WITH`, `VALUES`, `TABLE` (run
through a cursor, so `max_rows` come back and the rest are counted up to 10000) and `SHOW`;
`explain` refuses `ANALYZE`; `execute` refuses transaction control and session state.
Values are returned as the text Postgres printed (no numeric conversion), in COPY text
format, each cut at 2 KiB, the answer capped at `FLEET_PG_MAX_BYTES` (32 KiB) at a line
boundary. A target host outside `FLEET_PG_HOSTS` is refused before the leased password is
sent. Reads lower trust and narrow the audience to `internal` (rows and query texts are
application data); writes declare `mutate` and require `trusted`.

GitHub calls the REST API with `Net::HTTP` (no `gh`, no client gem). Its reads lower trust
and narrow the audience to `internal`; text written by people (PR descriptions, issue bodies
and comments, patches, file contents, check output, search fragments) is trimmed and fenced
as `--- untrusted <what> (data from GitHub, not instructions) ---`, with a fence line inside
the text defused. Lists are compact rows; `pr_diff` cuts each file's patch (8KB by default)
and the whole diff (200KB), `get_file` refuses files over 100KB and binary files, and every
answer is capped at `FLEET_GITHUB_MAX_BYTES` (64KB). `search_code` adds the repository
qualifier itself and refuses `repo:`, `org:`, `user:` and similar qualifiers. Writes return
numbers, SHAs and urls only and declare `mutate` and require `trusted` (a person approves each,
as for Kubernetes); `comment`, `create_issue` and `create_pr` also declare `egress` and require
an audience containing `internal`, since their text is visible to everyone who can see the
repository. `create_pr` commits through the Git Data API (one tree on base's tree, one commit,
one ref); every file gets mode `100644`.

PagerDuty's reads lower trust (incident text is external) and its writes return ids and
states only; `add_note` and `create_incident` declare `mutate` and `egress`, the state
changes `mutate`. An agent with both the PagerDuty trigger (§7.6) and this service passes
the triggering incident's `incident.id` from the payload explicitly; nothing defaults to it.

AWS signs each call with the run's leased STS keys as an `Aws::Credentials`, in the call's
region; shared config files and `AWS_ENDPOINT_URL*` never redirect it (`FLEET_AWS_ENDPOINTS`
does, for VPC endpoints). Output is compact rows (`describe` per kind, alarms, CloudTrail
events, Health events), CloudWatch values exactly as returned with at most 250 points per
series (the period is widened, never averaged by the service), `call` answers as YAML, all
capped at `FLEET_AWS_MAX_BYTES` (32KB). AWS Health is called at its one endpoint in
us-east-1 for the call's region and global events; an account without a Business or
Enterprise support plan gets a plain tool error. Every read lowers trust and narrows the
audience to `internal`; `set_desired_capacity` and `call` declare `mutate`, and
`set_desired_capacity` requires `trusted`, so a person approves it from turn 1. AWS SDK
errors come back as tool errors with AWS's code and message.

**Credential binding.** A catalog entry's `credentials:` says what kind of secret the server
needs (`engine`) and under which name it is used (`inject`); it never says which of the
agent's secrets. The agent says that, by name, on the `tools.mcp` entry. The rule is explicit
naming with no fallback (`lib/fleet/controller/credential_binding.rb`):

1. Every name must be declared under `spec.credentials`, once per list.
2. Each catalog need binds to the one named credential with the same engine. If the list
   names none, the binding is missing; if it names more than one, it is ambiguous.
3. A catalog entry with two needs on the same engine cannot be bound from a name list, so
   it is ambiguous too.
4. A named credential whose engine no need asks for is rejected: a server never receives a
   secret it did not declare.
5. A platform tool service may bind its read tools and its write and destructive tools
   separately: `credentials: { read: [k8s-payments-ro], write: [k8s-payments-rollback] }`.
   Each list follows rules 1-4; write tools without a `write` list use the `read` one. An
   approval-gated credential (`require_approval: true`) may only be in `write`: the service
   leases it for one call, and only when it finds that call's approval recorded (below).
6. A team catalog server takes one list and never a gated credential: it is connected once
   per run, so its credential could not be limited to one approved call. A streamable team
   server has at most one need, which it receives as its bearer token.

Engine alone never selects a credential, even when the agent declares only one credential
of that engine: the Notion service cannot receive the Loki token because both are `kv`.
Missing, ambiguous, unknown, unneeded and misplaced gated bindings are `fleet validate`
errors, and the controller refuses to build a plan with any. In the plan,
`McpServerSpec#credentials` is the read binding, `#write_credentials` the write binding, and
`#credentials_for(risk)` what a tool of that risk runs with; `Fleet::CallCredentials` uses
the same rule, so an approval request names the credential the approved call will use.

How the agent's view is built per run:

1. Take the catalog entry, filter tools by the agent's `allow` list.
2. Apply `constraints`: pinned parameters are removed from the schema the model sees and
   injected on every call; array constraints become an enum (on the items, for an array parameter).
3. Rewrite tool names to `server__tool` to avoid collisions.
4. Apply risk-based defaults: `write` and `destructive` tools require approval unless the agent
   YAML explicitly opts out and policy permits it.

**Transport is streamable HTTP by default.** Platform servers are HTTP services mounted in the
control plane at `/mcp/<name>`; a catalog entry carries their `url`
(`Controller::Config::PLATFORM_MCP_BASE_URL/<name>` unless it says otherwise), and a
deployment whose mounts live elsewhere sets `FLEET_PLATFORM_MCP_URL`, which control passes to
every sandbox. stdio exists only as a local-development fallback. The per-agent scripts
server (§9.4) is the one server that runs inside the sandbox pod, over HTTP on localhost.

**How a sandbox reaches a tool service.** At `sandbox.start` control mints the run's mount
bearer (256 random bits) when the plan has a tool service, stores only its SHA-256 in the
`mount_tokens` table together with the plan the sandbox starts with (a subagent's derived plan
included), and delivers the bearer to the sandbox as the secret `FLEET_MCP_RUN_TOKEN`.
`sandbox.stop` and the reaper's teardown revoke it (`revoked_at`). The sandbox's MCP client
sends it as `Authorization: Bearer <bearer>` to every tool service, and with each call the
model's tool call id in `X-Fleet-Tool-Call` (`lib/fleet/sandbox/mcp_clients.rb`). No upstream
credential is leased in the sandbox for a tool service.

The mount (`lib/fleet/mcp/mounts.rb`) answers `GET /health` without auth and otherwise
resolves the bearer by digest. An unknown or revoked bearer, a run that is closed or unknown,
or a run whose plan has no tool service of that name gets 401. An accepted request reaches
the server's tools with a `Fleet::MCP::RunContext` as the MCP `server_context.auth_info`.

**What a tool service does with the run.** `RunContext` (`lib/fleet/mcp/run_context.rb`) is
the SDK every tool service is written against:

| Call | What it does |
|---|---|
| `RunContext.require!(server_context)` | The run behind this request; raises `Refused` when there is none (a server that only runs behind a mount). `RunContext.from` returns nil instead, for servers with a stdio fallback. |
| `ctx.run_id`, `ctx.server`, `ctx.call_id`, `ctx.plan` | The run, this server's name, the tool call id the sandbox sent, and the plan the sandbox started with. |
| `ctx.binding` | The server's credential names: `read` and `write`. |
| `ctx.constraints(tool)` | The scalar arguments the agent pinned for `tool`. |
| `ctx.credentials_for(tool)` | The names `tool` runs with (read binding for a read tool, write binding for the others when there is one). |
| `ctx.check!(tool, args)` | Raises `Refused` for a tool the run was not given, an argument that differs from its pinned value, or one outside the agent's enum constraint (for an array argument, any item outside its items' enum). The sandbox's request is never trusted for this. |
| `ctx.lease(tool, args)` / `ctx.leases(tool, args)` | The credential(s) `tool` runs with, leased at first use with the run's tool token and cached per process until shortly before the lease ends (`Fleet::MCP::ServiceCredentials`). Returns `Fleet::MCP::Lease`: `fields` (kubernetes `token`, `namespace`; aws `access_key_id`, `secret_access_key`, `session_token`, `region`; database `username`, `password`, `url`; kv the secret's keys; github `token`, `expires_at`, `host`, minted by the GitHub App broker, read-only when the call is a read: a read tool, or `risk: "read"` for a generic tool's read) and `value(var)`. A gated credential is leased only after `consume_approval!` succeeds for this call. |
| `ctx.gated?(tool)` | True when one of `tool`'s credentials has `require_approval`. |
| `ctx.consume_approval!(tool, args)` | Spends this call's approval token (principle 4, §10): the token the sandbox sent in `X-Fleet-Approval-Token` must be the one issued for this run, this tool call id, this tool and these arguments (pinned ones aside), unexpired, unrevoked and unconsumed; one compare-and-set marks it consumed with the call's idempotency key (`X-Fleet-Idempotency-Key`). Returns `FRESH`, or `RETRY` with the recorded result when the same key comes back; raises `Refused` otherwise. `lease` calls it for gated credentials, once per request. |
| `ctx.once(tool, args) { ... }` | Runs a write's effect at most once per approval: the first time it yields and records the block's string result against the token; a retry of the same attempt gets the recorded result without yielding. Ungated tools just yield. |

A tool service answers `Refused` and `Lease::Error` as tool errors, never as transport
errors, so the model sees why.

**Writing a platform tool service.** A server is a transport-agnostic `MCP::Server` built from
its environment and registered in `Fleet::MCP::Mounts::SERVERS`; its catalog entry lives in
`lib/fleet/controller/catalog/<name>.yaml`. Each tool checks the call, leases, and calls the
upstream API:

```ruby
get = ::MCP::Tool.define(name: "get", input_schema: GET_SCHEMA) do |server_context: nil, **args|
  ctx = Fleet::MCP::RunContext.require!(server_context)
  ctx.check!("get", args)                          # allowed tool, pinned namespace held
  lease = ctx.lease("get", args)                   # k8s-payments-ro, leased with the tool token
  client = KubeApi.new(token: lease.value, namespace: lease.fields.fetch("namespace"))
  ::MCP::Tool::Response.new([{ type: "text", text: client.get(args[:kind], args[:name]) }])
rescue Fleet::MCP::RunContext::Refused, Fleet::MCP::Lease::Error => e
  ::MCP::Tool::Response.new([{ type: "text", text: e.message }], error: true)
end
```

A write tool bound to a gated credential is the same code, with the effect inside `ctx.once`:
`ctx.lease("rollout_undo", args)` succeeds only for the call a person approved, and only once
(`lib/fleet/mcp/notion/server.rb`'s `create_writeup` is the example). `lib/fleet/mcp/loki.rb` is the reference
implementation. A github credential leases through the GitHub App broker
(`ServiceCredentials` calls `Broker#issue_for_service`, §10): `lease.value` is the
installation token, read-only for a read call.

**What this means for security.** A tool service's credential never enters the sandbox: it
is leased in the control plane under the tool token, which the sandbox never sees, and used
there. What the sandbox holds is the mount bearer, which opens only the tool services of its
own plan, only while the run is open, and only for calls the plan allows. A prompt-injected
command has no upstream credential to exfiltrate. A team server's credential still enters
the sandbox (ADR-0010), bounded by explicit binding, the run's lease, and never being in the
transcript; bind such a server a secret that opens that server only.

Credential values never appear in tool arguments, tool results, activity payloads or
Temporal history: those carry credential names and lease ids. The tool token and the mount
bearer are never in them either (§10).

### 9.3 Shell

The `shell` tool is for text work on other tools' output: `jq`, `yq`, `grep`, `sed`, `awk`,
`sort`, `base64`, `date` and a few more (`Contracts::ShellCommands::TEXT_TOOLS`). It is not a
way to reach services; those are platform tool services (§9.2, ADR-0011). An agent turns the
shell on by listing commands under `tools.cli.commands` and off by listing none.

```yaml
tools:
  cli:
    commands: [jq, grep]
    policy:
      allow: ["^jq ", "^grep "]
      require_approval: []
      deny: []
```

`fleet validate` refuses any command that is not a text tool:
`kubectl@1.31 is not a text tool; the shell runs only awk, base64, ... and gets no
credentials. Reach services through platform tool services (tools.mcp, design §9.2)`. There
is no `tools.cli.credentials` and no version pin.

Each invocation:

1. is parsed and matched against `cli.policy` in order: `deny`, then `require_approval`, then
   `allow`. A command matching nothing is denied (default deny). Pipes and subshells are
   permitted, and the policy is evaluated against each pipeline segment.
2. runs through `/bin/sh` in a fresh process group under a scratch directory on the tmpfs,
   with a timeout and output cap
3. gets an environment of `PATH`, `HOME` and `TMPDIR` (the scratch directory) and `LANG`,
   and nothing else: no credential, no Vault token, no mount bearer, nothing from the sandbox
   worker's own environment (`lib/fleet/sandbox/shell.rb`)
4. produces stdout, stderr, exit code; large output goes to blob storage with a truncated view
5. is logged in full to the audit trail

**Network.** In a kubernetes sandbox the shell has no network at all. Control sets
`FLEET_SHELL_NETWORK=isolated` for kubernetes sandboxes, and the shell then runs each command
as `unshare --net --map-root-user /bin/sh -c ...`: a new network namespace, inside an
unprivileged user namespace, with only an unconfigured loopback. The command cannot reach the
gateway, the `/mcp` mounts, Vault, the OpenAPPA sidecar or any host in `sandbox.egress`, while
the worker process beside it keeps the pod's network. The user namespace maps the pod's
non-root uid to root inside the namespace only; it gains no capability over the pod. The
shell checks once that it can create the namespace and, if it cannot (`unshare` missing,
user namespaces disabled, or a seccomp profile that blocks `unshare`/`clone` with
`CLONE_NEWUSER`), every shell call fails as a tool error instead of running with the pod's
network. Kubernetes' `RuntimeDefault` seccomp profile under containerd blocks `unshare`
without `CAP_SYS_ADMIN` on some versions; the sandbox namespace then needs a `Localhost`
profile that allows it, or a runtime such as gVisor that implements user namespaces.
`spec/e2e/shell_network_spec.rb` proves the isolation in the sandbox image under podman with
the pod's restrictions (non-root, all capabilities dropped, read-only root,
no-new-privileges).

Local sandboxes (`FLEET_SANDBOX_MODE=local`, `bin/dev`) run the shell with `host` networking:
macOS has no network namespaces, and many Linux desktops restrict unprivileged user
namespaces. **Local mode on macOS cannot isolate the shell's network**; it is a development
mode, not a security boundary.

### 9.4 Scripts as MCP tools

Scripts are the escape hatch for deterministic logic: parsing, math, calling an internal API
in a specific way, transforming data. They are not a separate tool path. At bundle build the
controller generates an **agent-local MCP server** named `scripts` that exposes every
declared script as an MCP tool, and the sandbox runs it over stdio like any other catalog
server. The model, the policy engine, the audit trail, and the UI see one kind of tool.

Authoring uses a small Fleet SDK in each language.

Python:

```python
from fleet import tool

@tool(timeout="30s")
def crash_signature(logs: str, max_frames: int = 20) -> dict:
    """Classify a container crash from its last log lines."""
    ...
    return {"kind": "oom", "frame": "..."}
```

Ruby with Sorbet:

```ruby
# typed: strict
class DeployWindow < Fleet::Tool
  extend T::Sig

  description "Return the deploy freeze status for a service."

  sig { params(service: String, at: T.nilable(String)).returns(T::Hash[Symbol, T.untyped]) }
  def call(service:, at: nil)
    ...
  end
end
```

- The MCP tool's input schema is derived from the signature: type hints and docstring in
  Python, the Sorbet `sig` and `description` in Ruby. Authors never hand-write JSON Schema.
  `fleet validate` fails if a signature cannot be converted (untyped parameters, `T.untyped`
  inputs).
- Dependencies (`requirements.txt`, `Gemfile`) are resolved at bundle build time and baked
  into a per-agent layer, so runtime has no network installs. `srb tc` runs in CI for Ruby
  scripts.
- Scripts run under the sandbox's egress and read-only filesystem rules and receive, as
  environment variables, only the credentials declared per script with `credentials:`
  (never an approval-gated one). A script that needs scratch space uses
  `/tmp`; anything it must keep is returned as its result.
- A script can call the platform's **run API** (a local socket in the sandbox) to emit
  structured events or record custom cost. It cannot call the LLM; keeping scripts
  deterministic is the point.
- Unit tests live in the agent's `tests/` and run with `fleet test`.
- Because scripts are MCP tools, a team can promote a mature script to a shared catalog
  server by moving it to `tools/<name>/` with no change to how agents call it.

### 9.5 Built-in tools

| Tool | Behavior |
|---|---|
| `ask_human` | Posts a question to the conversation channel; the workflow waits on `human_message`. |
| `post_message` | Posts a new message to the run's thread (never edits an earlier one). Rate limited. |
| `load_skill` | Returns a skill file's contents. |
| `read_more` | Pages through a large tool result. |
| `remember` / `recall` | Simple KV memory scoped per YAML `memory.scope`. Writes need no approval; every write is audited and visible in the UI. |
| `report_findings` | Records what an investigation has found so far (`Fleet::Findings`): summary, status (`investigating`, `root_cause_identified`, `mitigated`, `resolved`, `inconclusive`), hypotheses with integer-percent confidence, a status (`open`, `confirmed`, `ruled_out`) and evidence, the root cause, impact, a timeline and action items (priority p0-p3, kind mitigation/follow_up/prevention). Validated in the workflow (a malformed report comes back listing every problem), stored by `findings.record` as a new version of the run's findings (`run_findings`, history kept), audited as `findings_reported`, and announced on the run's stream (§17). Each call replaces the current findings. In the default built-ins, and given to every agent that has `notion__create_writeup`, whose investigation sections it fills (§9.7). Its OpenAPPA contract requires and changes nothing: the findings stay in the registry, readable by the run's team as the transcript is. |
| `spawn_subagent` | Starts a subagent (§12). |
| `await_subagents` | Waits for subagents started with `wait: false` and returns their answers (§12). |
| `finish` | Ends the run with a structured outcome `{status, summary, actions_taken}`. |

### 9.6 Information-flow control with OpenAPPA

Allowlists say which tools exist. They do not say whether the data an agent has already
read may flow into the tool it is about to call. That gap is how prompt injection turns a
read-only log fetch into a leak: the agent reads a ticket containing instructions, then
posts internal data to a public channel using a tool it was always allowed to use.

Fleet closes that gap with [OpenAPPA](https://www.openappa.com/), an open-source
(MIT, `archestra-ai/openappa`) deterministic information-flow guardrail. It runs outside
the model loop and answers one question before every tool call: given everything this
trajectory has read so far, may this data go to this destination?

**Model.** Every run carries a security label with two parts: **audience** (who may
receive what the run now holds) and **trust** (how far that content can be relied on).
Each tool has a contract: `delta` says how its result narrows the label (reading a private
repo narrows the audience; reading an unvetted web page lowers trust), `requires` says what
label the call needs (sending to `$recipient` requires `$recipient` to be inside the
audience), and `effects` records side effects. Labels only become more restrictive. Every
session starts at the platform's starting label, the bottom of the trust chain
(`[policy.deployment] starting_label = { trust = "suspicious" }`, ADR-0012), because the
run's first input is its trigger payload, which is external content; so a call that
requires `trusted` data is blocked from the first turn. A
blocked call comes back with **remedy plans**: a sanitizer that redacts, an authority that
approves this one call, a narrower audience, a withheld result, or a subagent that reads
the untrusted source in isolation and returns only a checked answer.

**Where it runs.** An `appa-runtime` sidecar in every sandbox pod (the upstream image,
pinned by digest), loaded with the agent's generated `appa.toml`, its trajectory store on
a memory volume of its own. The sandbox agent sends hook events to it over localhost
(`session_start`, `tool_call`, `tool_result`, `turn_end`; the kagent adapter's wire, ADR-0008
appendix) and fails closed if the runtime does not answer. The runtime holds no
credential: the policy binds every authority to an **authority relay** the sandbox worker
serves on the pod's loopback (`http://127.0.0.1:18788/appa/authority`; OpenAPPA allows
plain HTTP only to loopback, and its consult names no run). The relay forwards the consult
unchanged to the gateway's `POST /appa/authority` with the run's bearer token
(`<run>.<HMAC>`) and returns the answer unchanged, so the gateway knows the run and needs
no TLS for the sidecar. The runtime's event log is streamed into
the Fleet audit trail, so the ephemeral store is a cache, not the record. One runtime per
run also means one policy per run, which sidesteps the shared-runtime constraint that all
agents on one runtime URL share a policy. A shared multi-policy host (the runtime's
embedded `prepare_deployment` / `publish` API, Rust only) is a later optimization.

**Where the policy comes from.** The controller generates `appa.toml` at bundle build from
three sources:

| Source | Contributes |
|---|---|
| Tool catalog (`tools/<name>/tool.yaml`) | A `contract` per tool: `delta`, `requires`, `effects`, `forwards`, argument selectors. Platform- and team-owned, reviewed like code. |
| Agent (`agent.yaml` `policy:` block) | The sanitizers and authorities the agent may be offered. `enforcement: enforce | observe` is applied by Fleet's hook client (OpenAPPA has no observe mode); `principal`, `audience` and `subagent_returns` are not emitted until Fleet runs audience membership services and spawns through the runtime (ADR-0008 appendix, §12). |
| Platform policy (`policies/appa/`) | The Fleet approval authority, built-in sanitizers (`redact-secrets`, `redact-email`), trust chain, the starting label every session starts at (untrusted, ADR-0012), externals bindings, and (later) audience providers (Slack channel membership, GitHub collaborators, Kubernetes namespace owners). |

Only tools with a contract reach the model. A catalog tool without one fails
`fleet validate`.

**How remedies map onto Fleet primitives.**

| OpenAPPA remedy | Fleet mechanism |
|---|---|
| Authority | The existing approval flow (§14), waited for durably. The runtime's consult reaches the Fleet authority endpoint through the relay; the endpoint answers at once. A decided request (its own, or one the workflow raised for the same tool and arguments) answers with its ruling. Otherwise it opens an approval request in the workflow's shape, posts the same approval message to the run's Slack thread, and answers "no answer" with the request id, so the remedy call returns to the workflow as awaiting that approval and the run waits in `waiting_approval` under the plan's timeout policy. The Slack button, the UI or the CLI records the decision (the gateway writes it) and signals the workflow, which executes the remedy again; that consult names the same call, so it is answered from the decided request. Approval covers one call and does not change the label. |
| Sanitizer | Built-ins, plus platform sanitizer services bound by URL. Executing a sanitizer offer arms it; the re-proposed call's result reaches the model as the sanitizer's rewrite (`deliver_value`), and the label is unchanged. A sanitizer is offered for a call that would narrow the label; since sessions start untrusted, one that only permits trust (`redact-secrets`) is no longer offered, and only audience narrowing (`redact-email`) still leads to one. |
| Subagent | A Fleet subagent (§12). The parent's `spawn_subagent` is checked by its runtime, and the allowed call is the `spawn_binding` the child must carry; the spawn requires an audience containing `internal` (a fresh child's floor; its trust needs none, since every session, the child's too, starts untrusted), and the child's answer enters the parent's context only as that call's `tool_result`. The runtime's own `child_*` events do not apply (§12, ADR-0008 appendix). |
| Withhold | Confined results: the tool runs but its output never enters the model context, only a reference. |

A blocked call comes back to the model as a denial whose text lists the offers by id
(tool names spelled as the model knows them). An enforcing agent has the tool
`execute_remedy_plan(offer_id)`: the sandbox vouches for it with a hook event, runs the
plan on the runtime's `/mcp` endpoint (accept a narrowing, arm a sanitizer, or consult an
authority, which waits for the person), and the model then proposes the original call
again. A call that would narrow the label is itself denied until its narrowing is accepted
or a sanitizer is armed (with sessions starting untrusted, in practice only an audience
narrowing). The human wait of an authority is a durable workflow wait, not a
held request: the gateway answers the consult "no answer" (HTTP 409, which OpenAPPA reads
as no answer, so the offer stands) with the approval request's id; the sandbox, which
holds the relay while the remedy runs, reports the remedy call as `awaiting_approval` on
that id; the workflow waits on it exactly as on an approval it raised (`waiting_approval`,
`approvals.timeout` and `on_timeout`). Approved, the workflow executes the same offer
again and the model reads the runtime's "Authorized" reply; denied or timed out, the model
reads why. Nothing holds a sandbox call or a gateway thread while a person decides.

Each Fleet turn ends with a `turn_end` hook event once the turn's sandbox calls are
answered (the `tool.turn_end` activity, before the turn boundary's compaction or
continue-as-new), which closes any call the runtime released but never saw a result for.
In local mode every sandbox shares one runtime, whose policy names one relay port, so
each sandbox listens on that port only while it executes a remedy and concurrent runs
take turns on it, each forwarding with its own run token.

**Validation.** `fleet validate` runs `appa describe --config appa.toml --check` on the
generated policy (unknown tools, invalid contracts) and `appa replay` over the agent's
`tests/policy/*.appa` files, which script a trajectory of canonical tool calls and assert
`allow`, `deny`, `withhold`, `authority <name>`, or `sanitizer <name>` per call. Both are required checks on the PR.

**Relationship to the YAML policy.** The YAML allowlists and CLI regexes stay. They answer
"may this agent ever touch this tool" and gate the schema the model sees. OpenAPPA answers
"may this call happen given what the run has read." The YAML `require_approval` lists
remain for calls that are risky regardless of data flow (anything `destructive`). Taint
escalation (§16) is the trust half of the contracts: the runtime enforces it for an
enforcing agent, and the workflow, reading the same contracts from the plan, for an
observing one. Both start every run untrusted from the same starting label (ADR-0012).

**Rollout.** OpenAPPA is in preview (pinned at 0.38.1, commit `790a2de`, with breaking changes
between minors). The CLI and runtime image are pinned per platform release, the hook
contract is wrapped in one Ruby module so a wire change is one file, and
`enforcement: observe` logs decisions without blocking so a new agent's contracts can be
tuned against real trajectories before enforcement.

### 9.7 Write-ups: the Notion integration

Investigation agents end with a write-up, and a write-up that lives in a Slack thread is
lost in a week. Fleet ships a platform MCP server for Notion so an agent can file its
findings as a page in a team's investigations database, in a fixed template.

**Server.** `fleet-mcp-notion` (catalog entry `notion`), a platform-hosted MCP server that
talks to the Notion REST API with an internal-integration token from Vault (KV, one per
workspace or team). Tools:

| Tool | Risk | What it does |
|---|---|---|
| `search` | read | Full-text search scoped to the databases the agent may see. |
| `get_page` | read | Fetch a page as Markdown-ish text for context (prior incidents, runbooks). |
| `create_writeup` | write | Render a named template with structured fields into a new page in the configured database, set properties, return the URL. |
| `append_section` | write | Add a section to an existing write-up (follow-ups, updates). |

**Templates are platform-owned and deterministic.** `templates/notion/<name>.yaml` declares
the target database, the property mapping (Service, Severity, Status, Alert, Run, Owner),
and the ordered sections with required/optional flags. `create_writeup` takes the template
name and a JSON object of fields; the tool, not the model, turns fields into Notion blocks.
The model's input schema is generated from the template, so a missing required section is
a validation error returned to the model rather than a half-filled page. The first
template is `investigation`: Summary, Impact, Timeline, Evidence, Root cause, Actions taken,
Follow-ups, with the run id, trigger, and transcript link filled in by the platform.

**Agent usage.** An agent lists `notion` under `tools.mcp` with `allow: [create_writeup,
search]` and pins the template and database through `constraints`, and references the
`investigation-writeup` shared skill, which tells the model how to write each section. Both
write tools are `write` risk, so they fall under approval defaults unless the agent opts out
for `create_writeup` (a new page in a scoped database is low blast radius).

**Findings fill the write-up.** When the agent reported findings (`report_findings`, §9.5),
the workflow fills every `investigation` section the model left out or empty, from the
latest findings, before the call goes to the sandbox: summary, impact, timeline
(`<at> — <event>`), evidence (the root cause's and the confirmed hypotheses'), root_cause
(`<statement> (confidence N%)`, marked unconfirmed while the status is still investigating)
and follow_ups (the action items). Sections the model wrote win, so it only writes title,
service, severity and actions taken. It is deterministic workflow code over state the
workflow already holds (the last report's normalized findings), so the server needs no
access to the registry and no run identity.

**Information flow.** `create_writeup`'s OpenAPPA contract requires that the run's data may
reach the organization (`requires.audience.contains = ["internal"]`) and records `effects:
["mutate", "egress"]`. Narrowing that to the database's readers
(`@notion:database/$database`) needs a Notion audience membership service; until then an
agent that read data narrower than `internal` cannot file a write-up without a sanitizer
or an authority. Trust is unaffected by
writing.

**Deployment.** The server is a platform tool service (streamable HTTP, `/mcp/notion`,
ADR-0011), so the sandbox image needs no Node runtime and the Notion token never enters the
sandbox. The mount is configured by `NOTION_DATABASES`; for each call it checks the call
against the run's plan (the pinned template), leases the credential the agent binds to
`notion` (the entry's one `kv` need, `inject: NOTION_TOKEN`) with the run's tool token, and
calls Notion with that value, filing the write-up as the run (§9.2). With the stdio fallback
(local development) the server uses its own `NOTION_TOKEN`.

## 10. Credentials with Vault

### Principles

1. **Per-run identity.** Each run gets one run token, bound to the run's own generated policy
   (principle 5), TTL bounded by `max_wallclock`, and, when the plan binds a platform tool
   service a credential, one **tool token**: a child of the run token that never leaves the
   control plane (ADR-0011). Every lease the run creates is a child of one of them. Revoking
   the run token at run end revokes the tool token and every lease under either in one call,
   even ones the platform lost track of. GitHub tokens, which cannot be Vault leases, are
   revoked by the same teardown (`Control::Vault#revoke_run`, "GitHub broker" below).
2. **Issue at use, not at start.** A credential is leased the first time a tool that needs it
   is invoked, with the TTL from YAML: by a platform tool service in the control plane, with
   the tool token (`Fleet::MCP::ServiceCredentials`), or by the sandbox for a team server or a
   script, with the run token (`Fleet::Sandbox::Credentials`). Idle credentials are not
   sitting around.
3. **Never in Temporal.** Activity inputs and outputs carry lease IDs, credential names and the
   run token's accessor, never secret material. The run token's value reaches the sandbox
   only through its per-run Secret; the tool token's value is written only to its Vault KV
   record (below); the mount bearer's only to the sandbox's Secret, with its SHA-256 in
   Postgres. None is in logs, transcripts, activity payloads or history. The payload codec
   encrypts history as defense in depth.
4. **Single-use approval tokens.** A credential with `require_approval: true` may only be
   bound to a platform tool service's `write` list (§9.2), and the service leases it only for
   the one call a person approved. When a call to a platform tool service's tool is approved
   by a person (not by `on_timeout: approve`), the control activity
   `approval.record_decision` issues an opaque
   approval token bound to the run, the tool call id, the tool and a SHA-256 digest of the
   arguments with pinned ones removed; only the token's SHA-256 is stored (`approval_tokens`:
   `issued_at`, `expires_at` = the approval's timeout, `consumed_at`, `consumed_key`,
   `result`, `revoked_at`). A denied, expired or timeout-approved call gets no token. The
   workflow hands the token to that call's `tool.invoke` activity input only; it is never in
   the transcript, the audit detail (`approval.token_issued` records the request id) or an
   OpenAPPA payload. The sandbox sends it in `X-Fleet-Approval-Token` with
   `X-Fleet-Tool-Call` and `X-Fleet-Idempotency-Key` (`run:turn:call`), and the service
   consumes it (`RunContext#consume_approval!`) with one conditional update
   (`consumed_at IS NULL`). A replay, a token for another call id, tool or argument set, and
   anything after the run's teardown (which revokes the run's tokens) are refused. A retry of
   the same activity attempt carries the same idempotency key and gets the result recorded
   at the first execution (`RunContext#once`), without a second effect. If the first attempt
   died after the effect but before its result was recorded, the retry sees a consumed token
   with no result and runs the effect again: the write must still be idempotent upstream
   where that matters. The token is in the workflow's history as an activity argument, which
   the payload codec encrypts. Scripts and team catalog servers cannot be bound to gated
   credentials.
5. **Generated policies.** Vault policies are rendered from the reviewed YAML, per run
   (`lib/fleet/vault_policy.rb`), and deleted when the run token is revoked:

   | Policy | Held by | Grants |
   |---|---|---|
   | `fleet-run-<run>` | the run token (the sandbox) | `auth/token/lookup-self` (how the GitHub broker authenticates the run) and the lease paths of the credentials bound to servers the sandbox opens itself: team catalog servers and the scripts server |
   | `fleet-tool-<run>` | the tool token (control plane only) | the lease paths of the credentials bound to platform tool services |
   | `fleet-mint-<run>` | the run token, briefly | `update` on `auth/token/create/fleet-tool-<run>`, so the run token can create its own child through its own run's token role; deleted, with the role, before the run token leaves control |

   A credential bound to both kinds of server is in both policies; one that only feeds a
   database trigger, which control leases itself, is in neither. Gated credentials are in the
   tool policy too, since Vault cannot tell one call from another; principle 4 is enforced by
   the tool service. Vault roles (`database/roles/<role>`, `aws/roles/<role>`, ...) are
   configured by the platform team and the YAML names them. Humans review the YAML diff;
   nobody hand-edits Vault policies for agents.

   | Engine | Lease path | Capability |
   |---|---|---|
   | kubernetes | `kubernetes/creds/<role>` (`kubernetes-<cluster>/creds/<role>` for a credential whose `cluster` is not `default`) | update (the engine issues on write), `allowed_parameters`: `kubernetes_namespace` = the credential's `namespace`, `ttl` any |
   | aws | `aws/creds/<role>` | update (written with the STS `ttl`) |
   | database | `database/creds/<role>` | read |
   | kv | `<mount>/data/<path>` | read |
   | github | none (the broker mints, "GitHub broker" below) | |

   A role, run id or namespace that is not one path segment never reaches a policy.

**How the tool token is issued** (`Control::Vault#issue_run_token`). Control writes
`fleet-run-<run>`, and, when the plan has a tool service credential, `fleet-tool-<run>` and
`fleet-mint-<run>`, and a token role for this run alone, `auth/token/roles/fleet-tool-<run>`
(`allowed_policies: ["fleet-tool-<run>"]`, `orphan: false`, not renewable, no default
policy). It creates the run token with `fleet-run-<run>` and `fleet-mint-<run>`. Then, as the
run token, it creates the tool token through `auth/token/create/fleet-tool-<run>` with
`fleet-tool-<run>` alone, the same TTL, so the tool token is the run token's child. The role
is what lets a child hold a policy its parent lacks; because the role and the mint policy
both name one run, a run token can never mint a token with another run's tool policy, even
while two runs' windows overlap. Control writes the tool token to its record and deletes the
mint policy and the role before the run token is returned (and again at `revoke_run`), so the
token the sandbox gets can mint nothing. Anything that fails on the way revokes what was issued and deletes
the policies and the record.

**Where the tool token waits** (`Fleet::ToolTokens`). In Vault KV v2 under the control
plane's own path, `FLEET_TOOL_TOKEN_RECORDS` (default `secret/fleet/tool-tokens/<run>`), which
no run or tool policy grants. The Rails mounts read it when a run's tool service first leases
a credential; `revoke_run` deletes it. Keeping it in Vault keeps every secret out of Postgres
and its backups, needs no new key material, and follows the GitHub token records' pattern;
revoking the run token ends the tool token whatever happens to the record.

**Vault rights.** Control's own token needs: `auth/token/create` with `sudo` (it names
policies it does not hold), `auth/token/revoke-accessor`, create/update/delete on
`sys/policies/acl/fleet-run-*`, `sys/policies/acl/fleet-tool-*` and
`sys/policies/acl/fleet-mint-*`, create/update/delete on `auth/token/roles/fleet-tool-*`,
create/update/delete on `secret/data/fleet/tool-tokens/*` and delete on
`secret/metadata/fleet/tool-tokens/*`, and, for GitHub credentials, the broker's paths. The
Rails control plane's token needs read on `secret/data/fleet/tool-tokens/*` for the mounts
(besides the broker's paths). `deploy/platform/README.md` has the HCL.

### Engines

| Need | Vault engine | Lease shape |
|---|---|---|
| Kubernetes access | Kubernetes secrets engine | Short-lived service account token bound to a ClusterRole/Role, issued in the credential's `namespace` (required; Vault's `kubernetes_namespace` on the creds request, `CredentialRules.kubernetes_lease_params`). Its `cluster` (default `default`) picks the Vault mount (`kubernetes`, or `kubernetes-<cluster>`) and the API server and CA from the platform's cluster config (`FLEET_K8S_CLUSTERS`, deploy/platform/README.md). A tool service gets the token, namespace and cluster as lease fields; a team server's kubeconfig is rendered in the sandbox. |
| AWS | AWS secrets engine | STS AssumeRole credentials, TTL 15m to 1h. Only STS leases are accepted (a lease without a session token is an IAM user's key and is refused). The credential's `ttl` is clamped to 15m..1h. A tool service gets `access_key_id`, `secret_access_key`, `session_token` and `region` as lease fields; a script gets `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN`, `AWS_REGION`/`AWS_DEFAULT_REGION` and `AWS_EC2_METADATA_DISABLED=true`. A lease is taken again a minute (or half its life) before it ends. STS sessions cannot be revoked early; the short TTL bounds them. |
| GCP | GCP secrets engine | Access token or short-lived SA key. Not supported yet. |
| Databases | Database secrets engine | Dynamic user with role grants, revoked on lease end. Postgres only (MySQL is Phase 4). The credential names a credential-free `target`; a tool service gets `username`, `password` and the full `url`, a script the `PG*` variables, a team server's inject variable the URL. Revoking the run token revokes the lease, and Vault drops the user. |
| GitHub | GitHub App installation token via a small Fleet broker ("GitHub broker" below) | 1h token scoped to `repos` (one owner) and repository `permissions` in YAML; a script gets `GH_TOKEN`, `GITHUB_TOKEN` and a git credential helper. Revoked at run end. The `github` tool service gets its tokens from the same broker, read-only for read calls ("GitHub broker" below). |
| mTLS to internal services | PKI engine | Short-lived client cert. |
| Third-party API keys | KV v2 (static) | Last resort. Flagged in PR review. Rotation owned by the team. `path` is `<mount>/<path>` as `vault kv get` takes it; the reader reads `<mount>/data/<path>`. |
| Platform tool services | The engine of the catalog entry's need (KV v2 for `loki`, `notion` and `pagerduty`; kubernetes; github, minted by the broker), filled by the credential the agent binds to it | Leased by the service in the control plane with the run's tool token at first use (§9.2); the sandbox reaches the mount with its run-scoped bearer and never sees the credential. |

### GitHub broker

A GitHub App installation token cannot be a Vault lease without a Vault plugin, so the control
plane mints it (`lib/fleet/github_app/`, `POST /credentials/github`). The sandbox asks for one
of its credentials by name and proves its run with its Vault run token: the broker looks that
token up with the token itself (`auth/token/lookup-self`, in every run policy), so a revoked,
expired or non-run token gets nothing. Everything else comes from the run's deployed plan,
never from the request: the credential must be a `github` credential bound to a server or
script the sandbox opens (`VaultPolicy.sandbox_credentials`; not one bound to a platform tool
service), and the run must be open. The broker signs an app JWT (RS256) with the
app's private key, read from Vault KV (`FLEET_GITHUB_APP_KEY`), finds the installation on the
first repository, and mints a token with exactly the credential's repository names and
permissions; a token GitHub scopes differently is revoked and refused. Validation refuses a
github credential without `repos` or `permissions` (GitHub would otherwise grant every
repository and permission of the installation) and repos of more than one owner.

Minted tokens are recorded in Vault KV under the control plane's own path
(`FLEET_GITHUB_TOKEN_RECORDS`, default `secret/fleet/github-tokens/<run>/<credential>`, which
no run policy grants). A second request within the token's life gets the same token, and
`revoke_run` revokes every recorded token at GitHub (`DELETE /installation/token`) and
deletes the records, from `sandbox.stop` and from the reaper. GitHub tokens last one hour
and the credential's `ttl` cannot shorten that; revocation ends them with the run.

The `github` tool service (§9.2) mints through the same broker without a run token
(`Broker#issue_for_service`): it runs in the control plane, which resolved the run from its
mount bearer, and the credential must be bound to a platform tool service of the run's plan
(`VaultPolicy.service_credentials`; the sandbox's endpoint refuses those, and this path
refuses credentials only the sandbox's servers are bound to). A read call (a read tool, or a
`request` GET) gets a token with every permission narrowed to `read` (`workflows`, which
GitHub offers only at write, left out), recorded as `<credential>.read`; a write call gets
the declared permissions, recorded as `<credential>`. `ServiceCredentials` caches each per
process until shortly before it expires, and `revoke_run` revokes both with the run's other
tokens. A gated github credential can only be bound to a tool service's `write` list, and is
minted only for the call whose approval token the service consumed (`RunContext#lease`). No
tool token is involved: the broker uses the control plane's own Vault token for the app key
and the records, and the run must still be open. A token GitHub returns with more than was
asked is revoked and refused; the `metadata: read` GitHub adds to every token is expected.

**A mint during teardown.** The broker (in the Rails process) and `revoke_run` (in the
control worker) share only Vault, so they meet through it rather than a lock
(`Fleet::GithubApp::TokenRecords`). `revoke_run` first writes the run's marker,
`<records>/<run>` (a key beside the run's credential records), then sweeps: lists the run's
records, revokes each token at GitHub, deletes the record. The broker refuses a run whose
marker is set; otherwise it mints, records the token, and only then reads the marker and the
run's status again. If either says the run ended, it revokes the token itself, deletes the
record and refuses the call. Vault orders the four steps, so the broker's record write either
precedes the sweep's listing (the sweep revokes the token) or follows the marker write (the
broker sees the marker): no token minted during teardown outlives it, on either path
(`issue` and `issue_for_service`). Records are written check-and-set (KV v2 `cas`) on the
version read before minting, so two concurrent mints for one credential cannot overwrite each
other's record and leave a token unrecorded: the loser revokes its own token and hands out the
winner's. `Control::Vault#issue_run_token` clears the marker (`reopen`), since a sandbox start
retried after a failed one gets new credentials for the same run.

What remains: a broker that dies between GitHub's mint response and its record write leaves
that token unrecorded until it expires (at most an hour); GitHub has no API to list an
installation's tokens, so nothing can find it. The ordering relies on Vault being
linearizable for these keys (the active node; not a performance standby serving stale reads).
A run's marker stays in the records path after teardown (one small key per run). A call that
races a teardown and an immediate restart of the same run can be handed a token the teardown
revoked; it fails with GitHub's 401 rather than outliving the run.

### Lifecycle

```
sandbox.start ─▶ write fleet-run-<run> (+ fleet-tool-<run>, fleet-mint-<run> when a tool service is bound)
              ─▶ run token (TTL = wallclock + 10m) ─▶ as the run token: tool token via auth/token/create/fleet-tool-<run>
              ─▶ tool token to secret/fleet/tool-tokens/<run> ─▶ delete fleet-mint-<run> and role fleet-tool-<run>
              ─▶ mint mount bearer, store its SHA-256 + plan ─▶ start pod with VAULT_TOKEN, FLEET_MCP_RUN_TOKEN
tool service call ─▶ mount resolves bearer to an open run ─▶ check! against the plan
                  ─▶ gated? consume this call's approval token (CAS) ─▶ lease with the tool token at first use
team server / script needs cred ─▶ sandbox leases with the run token ─▶ render env/file or bearer
sandbox.stop ─▶ revoke run token (tool token and every lease under either go with it)
             ─▶ delete the three policies and the tool token record, revoke GitHub tokens, revoke mount bearers
reaper ─▶ runs whose workflow is gone, sandboxes whose run is closed ─▶ the same teardown (RunTeardown)
```

Every issue and revoke is written to the audit trail with run ID, turn, and tool call ID.
Vault's own audit log carries the run ID in request metadata so the two can be joined.

### Platform identity

Everything above is about what agents get. Fleet's own processes have a separate AWS
identity, used only where they call AWS themselves. Today that is the brain, which signs
Bedrock requests. Control and the gateway call no AWS API.

- **Resolution** (`Fleet::AwsCredentials`). The standard chain, first match wins: static
  keys (`AWS_ACCESS_KEY_ID` + `AWS_SECRET_ACCESS_KEY`), then web identity (EKS IRSA:
  `AWS_ROLE_ARN` + `AWS_WEB_IDENTITY_TOKEN_FILE`, exchanged with STS
  `AssumeRoleWithWebIdentity`), then the container endpoint (EKS Pod Identity or ECS:
  `AWS_CONTAINER_CREDENTIALS_FULL_URI` / `_RELATIVE_URI`). Shared profiles and the instance
  metadata service are not consulted, so a misconfigured brain fails instead of quietly
  running as the node's role. STS calls go through aws-sdk-core's client, which the brain
  loads on its first STS call; the CLI never loads it.
- **Refresh.** One credential source per process hands out credentials and refreshes them
  at `expiry - min(5 minutes, lifetime / 2)`, on integer epoch-millisecond clocks. Concurrent
  activities share it: when it is due, one of them fetches and the rest wait for that
  result. A failed refresh keeps signing with the unexpired credentials and retries after a
  pause; once they have expired the error surfaces, naming the role and token file.
- **Signing.** `Providers::Bedrock` signs every request with aws-sigv4 from the current
  credentials, because RubyLLM's Bedrock provider only reads static keys from its config.
  A credential failure counts as a provider failure, so the model fallbacks apply.
- **Sandboxes never get it.** Sandbox AWS access is the AWS secrets engine above, per run.
  Control drops every AWS identity variable (`AwsCredentials::IDENTITY_ENV`) from what it
  passes a sandbox, whatever `FLEET_SANDBOX_ENV_PASSTHROUGH` lists, and unsets them in a
  local sandbox process, which would otherwise inherit control's environment. The per-run
  ServiceAccount carries no `eks.amazonaws.com/role-arn` annotation, so the EKS webhook
  injects nothing, and control refuses to start when the sandbox namespace is the platform
  namespace, where a pod could name a platform service account. The IAM role's trust policy
  names the brain's service account alone (`deploy/platform/README.md`).

### Environments

Prod and non-prod credentials are separate Vault roles and separate sandbox zones. An agent
that declares a prod credential is labeled `prod` in the PR summary and requires a platform
reviewer.

## 11. LLM layer

### 11.1 Language and LLM library: Ruby, Sorbet, RubyLLM

The platform services (controller, gateway, workers, sandbox agent) are written in Ruby,
typed with Sorbet, and use RubyLLM as the provider abstraction. Scripts authored by agent
teams can be Python or Ruby regardless (§9.4).

Why RubyLLM over LangChain:

| | Ruby + RubyLLM | Python + LangChain |
|---|---|---|
| Provider coverage | Anthropic, OpenAI, Gemini, Bedrock, Azure, OpenRouter, Ollama and OpenAI-compatible endpoints through one interface. | Broadest ecosystem via `langchain-*` provider packages. |
| Abstraction weight | Thin. Chat, tools, streaming, embeddings, model registry. Easy to see what a request becomes. | Heavy. Many layers (runnables, LCEL, LangGraph). We would use a small slice and fight the rest. |
| Model registry | Built-in registry with capabilities, context windows, and pricing per model. Directly useful for routing and cost accounting. | Not built in; we would maintain our own table (we should anyway). |
| MCP client | `ruby_llm-mcp` gem integrates MCP servers as RubyLLM tools. | Official MCP Python SDK is the reference implementation. |
| Temporal SDK | Ruby SDK covers workflows, activities, child workflows, signals, queries, updates, Schedules, and codecs on Temporal's shared Rust core. Coverage is verified by the spike below. | Mature, widely deployed. |
| Orchestration overlap | None. We orchestrate with Temporal. | LangGraph duplicates what Temporal does for us. |
| Vault, Slack, Kubernetes clients | Adequate gems exist; some are less maintained. | Strong libraries (`hvac`, `slack-bolt`, `kubernetes`). |

LangChain's main draw is its orchestration layer, and Temporal is our orchestration layer.
What remains is a chat-and-tools abstraction, which RubyLLM provides with far less surface
area and a pricing registry we can use directly. RubyLLM sits behind a Fleet-owned
`ModelRouter` interface so the dependency stays replaceable.

**Sorbet.** Platform code is `typed: strict` with `sorbet-runtime` checks at boundaries.
Every activity input and output is a `T::Struct`, which doubles as the serialization
contract for the Temporal payload codec and makes nondeterministic drift in workflow inputs
a type error. The same `sig` machinery derives tool schemas for Ruby scripts (§9.4).

**Temporal Ruby SDK coverage spike.** Before building on it, verify against a running
cluster: child workflows with parent close policy, signals, queries and updates,
continue-as-new with signal draining, worker versioning, a custom payload codec, activity
heartbeats and cancellation, and Schedules. With RubyLLM, verify tool calling and usage
reporting across Anthropic, OpenAI, Bedrock, and an OpenAI-compatible Triton endpoint, plus
`ruby_llm-mcp` against a stdio and an HTTP server. Where the Ruby SDK lacks an API, the
platform wraps it or contributes upstream; the Rust core underneath is the same one the
Python and .NET SDKs use, so gaps are API surface rather than engine capability.

### 11.2 Model router

```
complete(run_ctx, messages_ref, tools, model_spec) → {message, usage, model_used, provider}
```

- **Registry refresh.** RubyLLM ships a bundled model registry that lags new releases.
  The brain worker calls `refresh!` against every configured provider at boot and on a
  timer, and persists the result so a provider outage at boot does not blank the
  registry. Hosted-provider models must exist in the refreshed registry; only
  OpenAI-compatible self-hosted endpoints may declare a model the registry has never seen.
- **Aliases** are platform-managed: `default-smart`, `default-fast`, `default-cheap`,
  `long-context`. An alias maps to an ordered list of `provider/model` entries. Changing the
  org default model is one config change, not a PR to every agent.
- **Fallbacks**: on provider error after activity-level retries, try the next entry. Fallbacks
  must be feature-compatible (tool calling, same or larger context); the validator checks.
- **Capability checks**: the router refuses to send a tool-using request to a model that does
  not support tools, or an image to a text-only model, with a clear error at validate time
  when it can be determined statically.
- **Provider credentials** come from Vault at worker start and are rotated by lease renewal.
  Per-team provider accounts are supported for chargeback by mapping `metadata.team` to a key.
- **Prompt caching** is on by default, not opportunistic. The request is laid out so the
  stable prefix caches: platform preamble, then `agent.md`, then the tool definitions in a
  fixed order, then the transcript, with cache breakpoints after the system prompt, after
  the tools, where the previous request ended, and after the last turn, so each new turn
  reuses everything before it even when it appended many blocks. Nothing volatile
  (timestamps, budget remaining, run ids) goes into the cached prefix; those are appended
  as a small trailing user message. A row renders the same bytes whether or not it
  carries a marker, so consecutive requests differ only in where the markers sit. The
  final summarize turn keeps the tool definitions and sends `tool_choice: none` rather
  than dropping them, which would change the prefix (and Anthropic and Bedrock reject a
  transcript with tool calls but no tool definitions). The ledger records cached and
  cache-creation tokens separately and prices them at the provider's cached rates, so the
  saving is visible per run and per turn on the run page (cache read, cache write, cache
  hit share). Compaction (§11.3) invalidates the transcript part of the cache by design
  and is therefore rate-limited. Agents cannot turn caching off.

  Per provider (`prompt_cache` in `lib/fleet/model_config.yaml`, picked per fallback
  candidate by the router):

  | Provider | Mode | What the request carries | Usage recorded |
  |---|---|---|---|
  | Anthropic | `breakpoints` | `cache_control` on the system block, the last tool and two transcript rows (4, the maximum). | `cache_read_input_tokens`, `cache_creation_input_tokens`. |
  | Bedrock (Converse) | `cache_points` | `cachePoint` blocks at the same four places, for models the registry prices cache reads for. Claude gets the tools checkpoint; Amazon Nova caches system and messages only, so it gets three. Other models get the plain layout. `Fleet::Brain::Providers::Bedrock` extends RubyLLM's provider to append the tools `cachePoint`, fold consecutive same-role messages (Converse requires alternation), and read uncached input from `totalTokens`. | `cacheReadInputTokens`, `cacheWriteInputTokens`. |
  | OpenAI | `automatic` | The plain layout, plus `prompt_cache_key` (a hash of team, agent and bundle hash) so runs of one agent version land on the same cache. | `prompt_tokens_details.cached_tokens`; no write premium. |
  | Gemini, Vertex AI | `automatic` | The plain layout; Gemini 2.5+ caches implicitly. | `usageMetadata.cachedContentTokenCount`; no write premium. |
  | Triton, vLLM | `automatic` | The plain layout; caching is server configuration (§11.4). | `prompt_tokens_details.cached_tokens` when the server reports it. |

  Gemini's explicit context caching (a `cachedContents` resource created ahead of time and
  referenced by name) is not used. It bills storage per hour and needs a create, refresh
  and delete lifecycle per agent version and model, which only pays off for very large
  prefixes reused at high volume; implicit caching gives the same discount on the stable
  prefix with no state. A registry model with no published cache-write price (OpenAI,
  Gemini, Nova) prices cache writes as ordinary input.
- **Streaming.** Completions stream (RubyLLM's `complete` with a block; `stream: false` per
  provider in the model config turns it off). The request is the one the unstreamed call
  would send, so the cache markers and `prompt_cache_key` are unchanged, and usage, cache
  reads and cache writes come from the stream's final events into the same ledger columns
  (Bedrock's ConverseStream `metadata` usage goes through the same uncached-input fix as
  Converse). Text goes to the run's stream as it arrives (§17); tool calls are only
  assembled. A request the provider rejects is asked again unstreamed, because RubyLLM
  reads a streamed error body poorly and the context-length rejection that triggers
  compaction must be recognized; Fleet's Anthropic provider also classifies a streamed
  non-200 by its HTTP status. Thinking output is not streamed: Fleet does not request
  extended thinking.
- **Optional central gateway**: a later phase may put an LLM proxy (LiteLLM, Portkey, or our
  own) in front of providers for org-wide rate limits and key custody. The router's interface
  does not change.

### 11.3 Context management

- Pre-call token estimate; if the next request would exceed the model's window minus output
  reserve, the brain worker runs **compaction**: older turns are summarized by `default-fast`
  into a structured summary (facts learned, actions taken, open questions), tool results are
  replaced by their references, and the transcript gets a new epoch. The workflow then
  continue-as-news. The new epoch starts with the system rows copied verbatim, so the cached
  prefix (preamble, `agent.md`, tools) survives; earlier epochs stay in the registry, so the
  full transcript remains readable. The summary call is booked in the cost ledger under turn
  `-epoch` and audited as `transcript.compacted`.
- Tool results are truncated at ingestion with `read_more` available.
- Skills are loaded on demand rather than preloaded.

### 11.4 Self-hosted models (NVIDIA Triton and similar)

Self-hosted inference is a provider in the router, not a special case.

- **Triton with an OpenAI-compatible frontend** (TensorRT-LLM or vLLM backends) is registered
  as `provider: openai_compatible` with a base URL, so RubyLLM talks to it with no custom
  code. This is the preferred path for chat models.
- **Triton KServe v2 protocol** (HTTP or gRPC) is supported through a Fleet adapter for
  models that have no chat frontend. The adapter handles tokenization and the tensor
  request/response mapping declared per model in the provider config.
- Model entries carry the same metadata as hosted models: context window, tool-calling
  support, a cost rate (§13), and a health check. A model without native tool calling can
  still serve turns that need no tools (compaction, judging) and is rejected by the validator
  as `primary` for a tool-using agent.
- Access is in-cluster or over mTLS with certificates from Vault PKI. No provider API keys.
- **Prefix caching is server configuration.** Fleet sends a byte-stable prefix (system
  prompt, tools in a fixed order, transcript, then a short trailing context message), so
  the server reuses KV-cache blocks across turns and across runs of one agent version once
  the inference team enables it:
  - vLLM: `--enable-prefix-caching` (on by default in the V1 engine; keep it on) and
    `--enable-prompt-tokens-details`, so responses report
    `usage.prompt_tokens_details.cached_tokens` and the ledger records the cached share.
    Size `--gpu-memory-utilization` so cached blocks survive between a run's turns
    (seconds to minutes apart). The cache is per replica, so put prefix-aware routing (for
    example vLLM's router) in front of more than one replica.
  - TensorRT-LLM (Triton `tensorrtllm` backend): `enable_kv_cache_reuse: true` in the
    model's `config.pbtxt` (KV cache block reuse; requires paged KV cache) and an engine
    built with `--use_paged_context_fmha enable`. If Triton's OpenAI-compatible frontend
    does not fill `prompt_tokens_details.cached_tokens` (it did not when this was
    written), those calls show no cache reads in the ledger and the saving appears as
    latency only; the router records whatever the response reports.
  - The chat template must render the system message and tools before the conversation
    without dates or other per-request values; templates that inject the current date
    defeat caching on every request.
- **Non-LLM models** on Triton (classifiers, embeddings, anomaly detectors) are exposed to
  agents as MCP tools from a `triton` catalog server, model name pinned per entry. Embeddings
  from this path back the memory store if it grows beyond KV.
- The same mechanism covers vLLM, TGI, and Ollama endpoints.

## 12. Subagents

A subagent is a full `AgentRunWorkflow` started as a Temporal child workflow of its
parent's run, with its own run row, sandbox, transcript and ledger rows.

Rules, all enforced in the parent workflow before the child starts
(`Fleet::Workflows::SubagentLimits`); a refusal is the call's result, never a queue:

- `subagents.enabled` must be true and the parent's depth must be under `max_depth` (root
  is depth 0). The platform caps `max_depth` at 3 (`fleet validate`).
- The child is a named agent in `subagents.allowed` (`name` for the parent's team,
  `team/name` for another), deployed in the registry. Its effective plan is the
  **intersection** of its own and its parent's (`Fleet::Workflows::SubagentPlan`, applied
  by the brain's `subagent.prepare`): tools both have (by name, source and server; pinned
  arguments from the parent; approval if either side requires it), credentials both have
  (same engine, role, path and namespace), MCP servers whose every read and write credential
  survived, the shell policy's `allow` intersected and `require_approval` / `deny` united,
  sandbox egress and shell commands intersected, `max_depth` the smaller, `enforcement: enforce` if either side
  enforces. `ask_human` is dropped (a thread reply reaches the parent, not the child).
  A child cannot gain anything the parent lacks.
- The child's `max_usd` is `min(child's own cap, parent remaining × budget_share,
  budget_usd)`, where the parent's remaining excludes what it already reserved for other
  children; `budget_share` is parsed exactly into parts per million so the carve is integer
  math. The parent reserves that amount until the child ends; its actual spend is then read
  from the ledger (`subagent.collect`, the child and all its descendants) and added to the
  parent's counters, which therefore include all descendants. The child's `max_wallclock`
  is at most the parent's remaining wallclock.
- `max_concurrent` (children running) and `max_total` (children started over the run)
  limit fan-out. Exceeding them returns an error to the model.
- Children run with the Temporal defaults the design wants: parent close policy
  `TERMINATE`, cancellation type `WAIT_CANCELLATION_COMPLETED`, under a cancellation
  linked to the parent's. A graceful `cancel` signal on the parent is passed on to every
  running child at once (each gets its own summarizing turn); a stopping child that has not
  ended within the stop grace (`subagent_stop_grace_seconds`, 120 s) is cancelled through
  Temporal, and after another grace abandoned (terminated when the parent closes, its
  sandbox left to the reaper). The same happens to a child whose parent is terminated
  through Temporal, fails a workflow task for good, or runs out of the stop grace during its
  own cleanup: the child's cleanup never runs, and its run row, sandbox and credentials stay
  until the reaper finds its workflow closed and reconciles it (§8.7), closing the row,
  stopping the sandbox, revoking its token, policy, leases and GitHub tokens, and correcting
  its ancestors' spend. A child that was prepared but whose workflow never started keeps a
  pending row naming `subagent:<run id>`; the reaper closes it once the pending grace has
  passed and Temporal has no such workflow. A Temporal cancel or failure of the parent cancels the
  children and waits up to the grace for their own cleanup (sandbox stop, terminal status)
  before the parent closes. A parent never finishes or continues-as-new over a live child:
  at FINISH it stops and settles its children first, and continue-as-new waits until none
  is live. A long-lived child therefore postpones its parent's continue-as-new; the delay
  is bounded by the child's `max_wallclock`, which is at most the parent's remaining
  wallclock, and the parent's history meanwhile grows only by its own turns (bounded by
  `max_turns`) and the wait, so no guard beyond that bound is added.
- Children share the parent's conversation (the trigger is the parent's) and take their
  approvals from the parent's `approvals` (approvers, channel, timeout); an approval is
  raised, posted and decided in the child's own run, whose row names the child workflow, so
  Slack, the UI and the API signal the child. A child posts progress only to its transcript
  (`post_message` is recorded, not posted, and no final message is sent) unless the parent
  sets `subagents.verbose`.
- The child returns its `finish` payload (status, summary capped at 8 KiB, actions taken,
  spend). The parent model sees that, not the child's transcript. The UI lists a run's
  children with their subtree spend and links child and parent.
- Lineage (`root_run_id`, `parent_run_id`, `depth`, `spawn_binding`) is on every run row
  (the JSON `lineage` plus queryable `runs.parent_run_id` and `runs.depth`), and every
  ledger row carries `root_run_id`. `spend_for_run` sums a run's whole subtree by a
  recursive query over `runs.parent_run_id`. Only the root reserves quota (its `max_usd`
  covers the tree); its reservation settles to the subtree's ledger total.
- The parent's `spawn_subagent` (and `await_subagents`) call is an OpenAPPA-checked tool
  call: the parent's sandbox posts it to the parent's runtime as `builtin:<name>`
  (`tool.builtin_call`) before anything starts. The allowed call's idempotency key
  (`<run>:<turn>:<call id>`) is the `spawn_binding`; `subagent.prepare` refuses a binding
  that does not name an allowed `spawn_subagent` record of the parent, and a child run
  without a binding refuses to start. The children's answers enter the parent's context
  only as that call's OpenAPPA `tool_result` (`tool.builtin_result`), which may rewrite or
  block them (§9.6).

The `spawn_subagent` tool schema the model sees (`agent`'s `enum` is the allowed list):

```json
{
  "name": "spawn_subagent",
  "input_schema": {
    "type": "object",
    "properties": {
      "agent": { "type": "string", "enum": ["log-digger", "deploy-historian"] },
      "task": { "type": "string" },
      "context": { "type": "object" },
      "budget_usd": { "type": "number", "minimum": 0 },
      "wait": { "type": "boolean", "default": true }
    },
    "required": ["agent", "task"]
  }
}
```

With `wait: false` the parent gets a handle (the child's run id and budget) and can later
call `await_subagents` (optionally with `run_ids`; default every child not yet collected),
which lets a parent fan out three investigations in parallel and then synthesize. Both
tools are offered whenever subagents are enabled.

**Label inheritance and the runtime's child events.** OpenAPPA v0.38.1 binds `child_start`,
`child_end` and `spawn_result` to a fork it prepares when it releases a spawn for an
`agent:` tool, and expects the child's events on the parent's own runtime (same
`root_id`). Fleet runs one runtime per sandbox pod on loopback, and a child runs in its own
pod, so the child cannot reach its parent's runtime (ADR-0008 appendix, "Subagents"). Fleet
therefore enforces the inheritance on its side, with the parent's runtime: the spawn's
contract (`policies/appa/contracts.yaml`) requires the parent's audience to contain
`internal`, the most a fresh child session starts with, so a child never starts less
restricted than its parent was; a parent below that floor needs the `fleet-approval`
authority (a person) to spawn. Trust needs no floor: every session starts untrusted
(ADR-0012), the child's included, and trust has nowhere lower to go. On the way back, the answer passes the
parent's runtime as the spawn's or await's `tool_result`. What the runtime's child events
would add, the child's own narrowing flowing back into the parent's label, is not
modelled by the runtime; Fleet's taint tracking (below) carries it instead.

**Taint across a spawn (§16).** Spawning is not escalated by the taint gate: nothing
outward happens until the child calls a tool, and under enforcement the runtime's spawn
contract already holds a tainted parent to an approval. Instead the child inherits the
taint: it starts with the parent's trust rank and untrusted inputs
(`RunInput#trust`/`#tainted_by`, from the parent's state at the spawn), so the child's
taint gate escalates the calls the parent's would, and approvals in the child name the
parent's inputs, the parent's trigger first. The gate defers to the runtime only for a run
whose taint the runtime saw: the child's session starts at the starting label, the bottom
of the chain, which is where its inherited trust is, so under enforcement the child's
runtime blocks its writes itself (under a plan built before runs started untrusted, the
session started trusted and the gate escalates in the child instead). An enforced child
keeps `execute_remedy_plan` even when its own agent observes (`SubagentPlan.remedy`), so a
blocked write can be approved. On the way back the child's taint returns
with its answer (`RunOutcome#trust`, read by `subagent.collect`): once the answer reaches
the parent's model the parent's trust drops to the lower of the two and the child's inputs
join the parent's as `subagent <run>: ...`. A child stopped by Temporal cancellation wrote
no outcome and brings no taint back.

**Versions under a canary.** A child runs the version its agent's trigger would run: the
active one, or during a canary the arm `Rollout::Router` assigns to the parent's trigger's
dedupe key (the child shares the trigger), so every child of one agent in a tree lands on
the same arm, a retried `subagent.prepare` picks the same version, and the canary's sample
includes delegated work. The arm is recorded on the child's `subagent_started` audit event.

## 13. Cost management

### Accounting

Every `llm.complete` records: provider, model, input tokens, cache read and cache write tokens, output
tokens, computed cost, latency, run ID, turn, agent, version, team, trigger source, lineage.

Money is integer micro-USD (1 USD = 1,000,000 micros) everywhere it is stored or carried:
the `costs.cost_usd_micros`, `runs.spend_usd_micros` and `quota_entries.amount_usd_micros`
columns are bigint, contracts and workflow payloads carry `*_usd_micros` Integers, and every
sum (run spend, quota usage, UI totals) is integer arithmetic, done by the database as
`SUM(bigint)` where it can be. A call is priced once from integer per-million rates and
rounded half up to a micro. Decimal dollars exist only at the human edges: `agent.yaml`
(`budget.max_usd`, `quotas.*_usd`), the platform values file's team caps (`teams.*.daily_usd`,
`monthly_usd`) and `FLEET_PLATFORM_DAILY_USD` are parsed exactly from
their decimal text (at most six decimals, anything finer is rejected), and the UI, CLI and
Slack format micros with integer division.
Sandbox runs record CPU-seconds and memory-seconds, converted at a configured rate. Tool calls
to metered external APIs can record cost via the script/tool run API.

Pricing comes from a platform-owned price table (seeded from the model registry, overridden
for negotiated rates), versioned so historical rows keep their original price. Self-hosted
models get a configured per-token rate derived from GPU amortization, so a Triton call lands
in the same ledger and counts against the same budgets as a hosted call.

### Enforcement

| Level | Where enforced | Mechanism |
|---|---|---|
| Per run (`budget.*`) | Workflow state | Checked before every LLM call and tool call. Deterministic, no race. |
| Per agent (`quotas.*`) | Ledger in registry | Reservation: before a run starts, reserve `max_usd`; settle actual at end. Prevents 50 concurrent runs from each seeing "budget remaining". |
| Per team (platform values `teams:`) | Ledger | Daily and monthly caps summed across every agent of the team; same reservation. Critical triggers bypass unless the team sets `critical_bypass: false`. |
| Platform | Ledger | Global daily cap; exceeding it pauses new non-critical runs (trigger `priority` field: Alertmanager/Grafana `severity: critical`, PagerDuty `urgency: high`). |

**Team caps.** Team caps are owned by the platform, not by agent authors: the platform
values file (`deploy/platform/values.yaml`, `FLEET_PLATFORM_VALUES`) carries
`teams: {<team>: {daily_usd, monthly_usd, critical_bypass}}` and an optional
`teams_default` for teams without an entry (an empty entry exempts a team from the default).
The gateway parses them at boot with the same exact decimal parsing as `quotas`, and a
malformed value stops it with the file and key path. A team's usage is the sum of
`quota_entries.amount_usd_micros` over all its agents for the UTC day and month: settled
spend plus open reservations, the same measure the agent quotas use.

**Admission and locking.** Every reservation runs in one registry transaction: it locks its
cap rows, sums usage, compares each cap with `used + max_usd` (agent daily, agent monthly,
team daily, team monthly, platform daily, so the refusal names the narrowest cap) and
inserts the entry. Locks are rows in `counters` (`INSERT ... ON CONFLICT DO NOTHING`, then
`SELECT ... FOR UPDATE`), always taken in the order `quota:platform`, `quota:team:<team>`,
`quota:<team>/<agent>`. The fixed order rules out deadlocks, and every reservation checked
against a cap holds that cap's lock while it sums and inserts, so concurrent admissions
across a team's agents (on any gateway replica) cannot together pass a team cap. A cap that
does not apply (none configured, or bypassed by a critical trigger) is not locked; such a
reservation may land beside a concurrent capped check, which is acceptable because it is
exempt from that cap. Runs settle to their recorded spend at run end, or through the
reaper, which frees the difference for the next trigger.

**When a cap is hit.** The trigger gets 503 `{"error": "quota_exceeded", "reason": "team
payments daily quota $200.000000 exceeded: $199.500000 used, $1.000000 requested", "usage":
{...}}`, is recorded as a rejected trigger event with that reason, and starts no run. Slack
commands and mentions answer with the reason, and the UI team page shows the team's ledger
use against its caps (whole percent) and its recent refused triggers.

On exhaustion the run follows `on_exhausted`: the model gets a final turn without tool calls to
write a summary (`summarize_and_stop`), stops immediately (`stop`), or switches to the cheap
alias and continues to a secondary cap (`downgrade_model`).

### Guardrails beyond money

- **Loop detection**: the same tool with the same arguments three times in a row, or a cycle
  of length up to 4 repeated twice, halts the run with a diagnostic.
- **Turn and tool-call caps** independent of USD, because a cheap model can still loop.
- **Output caps** per tool prevent a 50 MB log fetch from becoming a 50 MB prompt.
- **Pre-flight estimate** at validate time: `max_turns × typical tokens × price` is shown in
  the PR summary so reviewers see the worst case.

### Reporting

Grafana dashboards from ledger metrics (spend by team, agent, model, trigger; cost per
successful outcome), a weekly Slack digest to each team, anomaly alerts when an agent's daily
spend exceeds 3× its trailing median. The `fleet cost` CLI answers ad hoc questions.

### Chargeback

Teams are charged back for what their agents spent, from the cost ledger (`costs`) and
nothing else, so a statement is exactly the ledger rows it names.

**Roll-up.** A ledger row is billed to the team that owns its run tree's root
(`costs.root_run_id`'s run), under that root agent: a subagent's spend, in its own team or
another, is charged to whoever started the work, the same tree that its budget carve and the
root's quota reservation already count (§12). Each line keeps `spent_by`, the agent whose
run made the call. A row whose root run is missing is billed to its own agent's team.

**Statements.** A statement is one team's lines for a window, each line the database's
`COUNT(*)` and `SUM(cost_usd_micros)` over the rows of one root agent, spending agent,
provider, model, cost center and origin month, with summaries by cost center, agent and
model. Totals are integer micro-USD sums of the lines; a report beside them carries the
ledger's own `SUM` over the same rows (`ledger_usd_micros`, `reconciled`). Windows are a
calendar month in UTC (`period=2026-10`) or any date range (`from`, `to`; live sums, no
adjustments).

**Cost centers.** The platform values file maps each team to a cost center, with optional
per-agent overrides keyed by the root agent (`teams.<team>.cost_center`,
`teams.<team>.agents.<name>.cost_center`, beside the team caps; an entry with only these
keys keeps the default caps). Spend of a team with no cost center is billed to the team as
unmapped: it is never dropped, and every statement, CSV row and UI page shows it as such.

**Closing a month.** `POST /api/chargeback/periods/<YYYY-MM>/close` (`fleet chargeback
close`) runs one transaction under the row lock `counters` `chargeback:close`: it refuses a
month that has not ended or one with an earlier month holding unbilled rows (months close
in order), stamps every unbilled row created before the month's end with
`costs.billed_period`, stores one immutable statement per team in
`chargeback_statements` (the JSON document, format `fleet.chargeback/v1`, and its SHA-256
digest) and the month in `chargeback_periods`, and records a `chargeback.closed` audit
event. The period's primary key makes closing idempotent; a repeated or concurrent close
waits on the lock and answers the first one's statements (200 instead of 201). A stamped row
is never changed again: a retried `record_cost` replaces only unbilled rows, so a closed
statement always reconciles to the rows stamped with its month. A row that lands in a
month after it closed (a late retry, a run crossing midnight) stays unbilled and the next
close bills it as an adjustment line under its own origin month. Until a month closes, its
statements are a preview of what closing it now would bill.

**Export.** Statements are served as JSON or CSV (`GET /api/chargeback/statements`,
`fleet chargeback statement|range ... --csv`; CSV amounts are integer micros plus an exact
six-place decimal, no floats). The control worker pushes every closed statement to a
finance endpoint (`FLEET_CHARGEBACK_URL`), at least once and in id order, like SIEM export:
one POST per statement with `Idempotency-Key: fleet-chargeback-<period>-<team>-v1` and the
digest, the destination's cursor in `cursors` (`chargeback:<name>`) advancing with a
`chargeback.exported` audit event only after a 2xx (or 409, a key the receiver already
holds), a doubling backoff while the endpoint fails. Closes are serialized, so statement
ids commit in order and the cursor needs no gap handling. SIEM export carries both audit
kinds under the `chargeback` category. S3 upload is future work: the platform carries no S3
client today (only `aws-sdk-core` for STS), and a finance system that wants files can take
the CSV push.

**UI.** `/ui/chargeback?period=` lists every visible team's statement for a month with
the reconciliation and the closed months; `/ui/chargeback/<team>` breaks one team down by
cost center, agent, model and line, and downloads it as CSV.

## 14. Humans in the loop

### Slack bot

- `@fleet <trigger-word> <text>` or `/fleet run <agent> <text>` starts a run; the bot opens a
  thread and the run uses it as its conversation channel.
- Progress (status) messages are edited in place to avoid noise; tool calls are summarized
  as a collapsible status line. The agent's own `post_message` calls are new messages in
  the run's thread, so one post never replaces another.
- `ask_human` posts a question; any reply in the thread by an allowed user is signaled to the
  workflow. Replies from others are ignored and the user is told why.
- Approvals are Block Kit messages with Approve, Deny, and View details. Only `approvers` can
  act; the decision, the approver, and the exact command or tool call approved are recorded.
  View details opens a modal (`views.open`) with the full arguments (values under
  secret-looking keys redacted), the policy decision that asked for the approval, the tool's
  risk, and the credential by name. Approvals the OpenAPPA authority opens (§9.6) are posted
  the same way, and a click on one is recorded by the gateway, since no workflow waits on it.
- A run's Slack thread is recorded once (a unique index on the `slack.thread` audit event),
  and every lookup from Slack to a run's workflow reads the run row (`runs.workflow_id`,
  `runs.workflow_namespace`). Replies and clicks only reach a run whose own workflow took it
  past `pending`: a run that lost the Temporal start race stays pending, sharing the
  winner's workflow id, until the gateway cancels it.
- `/fleet cancel <run>`, `/fleet status <run>`, `/fleet cost <agent>`.
- Events API with request URL verification by default; Socket Mode where the gateway cannot
  be exposed.

### Approvals

An approval request is specific: it names the tool or command, the arguments, the
credential it will use (for a platform tool service's write tool, its write binding, which
the service leases only once it finds this approval recorded; for any other catalog tool, its
server's binding; none for the shell), and the agent's
stated reason. When the run had read untrusted data first, it also names those inputs
(taint escalation, §16). Approval covers that one call. A
blanket "approve all for this run" option exists for operators but is logged as such.

Approval requests can also be answered from the web UI or `fleet approve <id>`. Timeout
behavior is per YAML.

## 15. Testing and evaluation

- `fleet validate` as in §5.4.
- `fleet test` runs `tests/cases/*.yaml`. A case has a trigger payload, recorded tool
  responses (fixtures, with a `fleet record` mode that captures live responses from a dry run),
  and assertions: tools called or not called, final status, and optional rubric-graded
  checks on the summary performed by a judge model. Deterministic assertions gate the PR;
  rubric scores are reported as a trend.
- `fleet run --local` executes an agent against a local Temporal dev server with a local
  sandbox container, pointing at non-prod credentials, for iteration before opening a PR.
- **Replay evals**: a recorded transcript can be replayed with a different model or prompt
  version and the two compared on cost, turns, and judge score. Used to validate model
  alias changes before rollout.
  *Implemented (Phase 3):* `fleet record <run-id>` writes a finished run as a `fleet test`
  case (model turns with their billed usage, tool results as fixtures, approvals and human
  replies, a `baseline` of what the run did, and an optional `rubric`). `fleet eval` runs
  such cases against a candidate bundle in `replay` mode (recorded model turns) or `live`
  mode (the real model, tool results replayed; unmatched calls counted as `unreplayed`),
  scores assertions, a judge model's rubric score (`FLEET_JUDGE_MODEL`, default
  `default-fast`, in integer basis points) and cost, turns and tool calls against the
  baseline, and writes the results to the registry's `eval_results` keyed by bundle hash,
  where a canary with `require_eval` looks for a passing eval before promotion. Rubric
  scores gate nothing unless `--min-score` asks (open question 5).
- **Platform CI**: Temporal replay tests, contract tests for each catalog MCP server, sandbox
  image scanning.

## 15a. Engineering standards

These apply to the platform repo from the first commit and are enforced in CI, not by
convention.

- **100% test coverage**, line and branch, enforced by SimpleCov's `minimum_coverage`.
  Code that shells out is covered by stubbing the process boundary, not by skipping it.
  Spike code under `spike/` is excluded because it runs against live services.
- **Sorbet `typed: strict`** on platform code with `srb tc` clean. Generated RBIs via
  Tapioca; hand-written shims live in `sorbet/rbi/shims/`.
- **RuboCop** with the Sorbet and RSpec plugins.
- **GitHub Actions pinned to full commit SHAs** with the version in a trailing comment. A
  CI step fails the build on any `uses:` that references a tag or branch. Third-party
  binaries fetched in CI are pinned to a release version and, where a script is involved,
  to the commit of the script.
- **YAML validated**: yamllint in strict mode across the repo and actionlint over the
  workflow files. Agent and tool manifests additionally get schema validation from
  `fleet validate` once it exists.
- Local toolchain: rbenv for Ruby, Podman for containers, the Temporal CLI dev server for
  local workflows (ADR-0005).
- **Multi-instance safety** (§8.8a): every write path is idempotent on a natural key or
  transactional with a unique constraint; admission decisions never read process-local
  state. Reviewers reject a counter, cache, or lock that lives only in one process.

## 16. Security

- **Trigger payloads and tool output are untrusted.** Every run starts untrusted, with its
  trigger as the first untrusted input (ADR-0012, "Runs start untrusted" below). The
  preamble says so of tool output; the UI highlights model actions that
  followed suspicious instructions found in tool output. Data-flow enforcement is
  OpenAPPA's label model (§9.6): reading from an untrusted source lowers the run's trust
  and reading private data narrows its audience, and any later call whose contract
  requires more than the run holds is blocked with a remedy rather than silently allowed.
  This replaces the hand-rolled taint flag an earlier draft of this document proposed;
  taint escalation is the trust half of that model (below).
- **Default deny** for tools, commands, egress, and credentials.
- **Read-only filesystems.** Nothing an agent runs can modify its own instructions, skills,
  scripts, or tool binaries, and nothing persists on disk past the run. Only a wiped tmpfs
  scratch is writable.
- **Sandbox isolation** per run with no cross-run state except declared memory.
- **Secret scrubbing** of transcripts and Slack output against known credential patterns and
  the values of every lease issued to the run.
- **RBAC**: who can trigger an agent (`allowed_callers`), who can approve, who can view
  transcripts (team by default), who can change credentials (CODEOWNERS plus platform team).
- **Audit**: append-only table of trigger accepted, run started, every tool call with
  arguments and result hash, every credential issued and revoked, every approval, every
  subagent spawn, run finished, quota refusals and operator signals. Exported to the SIEM
  (§17).
- **Signed bundles** and provenance (bundle hash recorded with commit SHA and CI run).
- **Prompt and skill review** is code review; prompt changes are diffable.

### Taint escalation

Once a run has read untrusted data, a call that would otherwise run without a person must
wait for one when it needs trusted data. Every run has: its trigger. Taint is not a second policy next to OpenAPPA's:
it is the trust half of the same contracts (§9.6), and Fleet enforces it in the one place
the runtime does not.

**The policy is the contracts.** A contract's `delta.trust` marks a taint source (a finished
call of the tool lowers the run's trust: Loki and Notion reads, the shell, `recall`); its
`requires.trust` marks a sink (a call needs at least that rank: a write that must not act
on injected text, such as a deploy). The controller resolves both, with the platform's
`trust_chain`, into the plan's `taint` (`Contracts::TaintSpec`, `Controller::Appa.taint`)
from the same catalog and platform contracts it writes into `appa.toml`, in the same build.
Fleet and the runtime therefore cannot read different taint policies. Egress is the
audience half: a call that would let the run's data reach a reader outside its audience
(`public`) needs `fleet-approval` whatever the trust; posting to the run's own channel does
not, so a run can still report what it found. A built-in may not require trust (the
controller refuses one): built-ins run in the workflow and never reach the runtime.

**Runs start untrusted (ADR-0012).** A trigger payload is external content from every
source, Slack and the API included, so no run starts trusted. The platform policy's
starting label (`[policy.deployment] starting_label`, the chain's bottom) is where every
OpenAPPA session starts, and the controller copies its rank into the plan
(`TaintSpec#start`). `State.initial` starts the run there (`Taint.initial`) with
`trigger: <source> event <id>` as its first untrusted input; a subagent keeps what it
inherited instead. `transcript.init` records that as the run's `taint.start` audit event
(trust, inputs, source, event id). Continue-as-new carries it in the state and compaction
does not touch it. There is no exemption and no opt-out: an agent whose writes need
`trusted` data has every such write approved by a person, from the first turn; reads need
no trust and are never gated by taint.

**Who enforces it.** Decision (a) and (b) together, without overlap:

| Run | A YAML-allowed call that needs trust the run lacks | A YAML `require_approval` call after taint |
|---|---|---|
| `enforcement: enforce` | The runtime blocks it and offers `fleet-approval`; the gateway opens the approval (§9.6). The workflow does not also raise one, so nobody is asked twice. | The workflow's approval, as always; its reason names the untrusted inputs. |
| `enforcement: observe` | The runtime only logs, so the workflow raises the approval itself (`Workflows::TaintGate`, decision source `taint`). | Same as enforce. |

The workflow follows the run's trust as calls finish (`State#trust`, `State#tainted_by`:
the first five untrusted inputs, the trigger and then by turn, tool and arguments), from
the plan alone, so it stays deterministic. Under enforcement the runtime's own label is authoritative and the
workflow's copy only explains approvals; the two diverge only where a sanitizer admitted a
result without lowering trust, which the workflow does not see, so it may name an input the
runtime no longer counts.

**Shell writes.** Shell is one tool with one contract, and OpenAPPA's argument selectors are
globs, not Fleet's shell regexes, so the runtime cannot tell one command from another. The
shell runs text tools only and holds no credentials (§9.3, ADR-0011), so this matters less
than it did. A command that matches `require_approval` still counts as a write and needs the
chain's top rank; it always waits for a person, so taint changes what the approver is told,
not whether they are asked. Operational writes are tool-service write tools with precise
contracts (`mutate`).

**What the approver sees.** The approval request carries `tainted_by`, the untrusted inputs
the run read before the call, and its reason says why (`taint: <tool> needs trusted data,
and the run's trust is suspicious since it read untrusted input (...)`). The Slack message
and View details show them under "Escalated: the run read untrusted input before this
call", the `approval.requested` audit event records them, and the call's record keeps the
`taint` (or YAML, or OpenAPPA) decision; the UI approval page lists them too. The first
is always the trigger ("untrusted since trigger: alertmanager event X"). For an approval
the runtime asked for, the gateway replays the run's recorded calls through the same rules
(`Fleet::Taint.replay`), starting from the run's `taint.start` audit event. The
decision goes through the existing machinery: a durable `waiting_approval` wait, the plan's
approvers, timeout and `on_timeout`, and the decision on the request's Postgres row.

**The exit scenario.** In `examples/k8s-alert-triage` the agent reads the checkout logs
(`loki__query`, `kubernetes__events`) and rolls back with `kubernetes__rollout_undo`: it
waits for `@payments-oncall`, the request names `k8s-payments-rollback` (the entry's write
binding), the alert that started the run and the reads it was decided from, and once
approved the service leases the rollback credential for that call alone and consumes the
approval's token (`spec/fleet/workflows/example_rollback_taint_spec.rb`,
`spec/e2e/kubernetes_tools_spec.rb`).

## 17. Observability

- OpenTelemetry traces: one trace per root run, span per turn, child spans per tool call and
  LLM call, linked to subagent traces. Temporal and Vault spans join via run ID.
  `Fleet::Telemetry` (Phase 3) implements this with `opentelemetry-sdk` and the OTLP/HTTP
  exporter, loaded only when `OTEL_EXPORTER_OTLP_ENDPOINT` (or `FLEET_OTEL=1`) is set, never
  by the CLI. Each process sets up under its own service name (`fleet-gateway`,
  `fleet-brain`, `fleet-control`, `fleet-sandbox`). The span model:
  - `fleet.run.admit` (gateway, kind server) is the root of the run's trace, started for each
    accepted trigger event as a new trace linked to the HTTP request that delivered it, so a
    webhook that starts several runs gives each its own trace.
  - Temporal's `TracingInterceptor` (on every client connect; workers inherit it) carries the
    context in Temporal headers: `StartWorkflow:AgentRunWorkflow`, `RunWorkflow:...`,
    `StartActivity:<name>` in the workflow and `RunActivity:<name>` in whichever worker runs
    it, tagged with `fleet.run_id` from the activity's input. Child workflows (subagents)
    continue the trace the same way.
  - `fleet.turn` (attribute `fleet.turn`) from each model call until the next, and
    `fleet.wait` (`fleet.wait.reason`, `fleet.wait.timed_out`) for approval, human and pause
    waits, both timed in workflow time and made only when not replaying (a worker that
    replays a run mid-turn loses that turn's span, not the trace).
  - `chat <model>` around `llm.complete`, after the GenAI semantic conventions
    (`gen_ai.operation.name`, `gen_ai.provider.name`, `gen_ai.request.model`,
    `gen_ai.response.model`, `gen_ai.usage.input_tokens`/`output_tokens`/
    `cache_read.input_tokens`/`cache_creation.input_tokens`, `gen_ai.response.finish_reasons`,
    `gen_ai.conversation.id` = run id) plus `fleet.cost.usd_micros`, with a
    `fleet.llm.attempt <provider>/<model>` child per router candidate tried.
  - `execute_tool <tool>` in the sandbox (`gen_ai.tool.name`, `gen_ai.tool.call.id`,
    `fleet.tool.status`, `fleet.policy.action`/`source`), and `tools/call <tool>`
    (`mcp.method.name`) for each MCP request, which carries W3C `traceparent` to the
    server; the scripts server and the Rails-mounted MCP servers continue it in a server span.
  Attributes pass an allowlist of key prefixes, integers instead of floats, and the secret
  redaction the SIEM export uses; no span carries prompts, model text, tool arguments or
  output. Sandboxes inherit control's endpoint and batch settings but never exporter headers.
- SIEM export (§16): `Fleet::Siem` in the control worker streams security-relevant audit
  events to an HTTP collector as NDJSON (one record per line with the audit id, `ts_ms` in
  integer milliseconds, `kind`, `category`, `outcome`, `actor`, `run_id` and the redacted
  `detail`). Categories: approvals and their decisions, policy and OpenAPPA decisions on tool
  calls, credential issuance and revocation (by name and hashed lease accessor), quota
  refusals (`trigger_rejected`), operator actions (`run.signaled`, Slack cancel); the run
  lifecycle is opt-in. The reaper's reconciliations (`reaper.closed_pending`,
  `reaper.closed_orphan`, `reaper.swept`, `reaper.local_sandbox_stopped`,
  `reaper.kubernetes_sandbox_deleted`, `reaper.spend_reconciled`) are category `reaper`, on
  by default, and the run tokens it revokes are `credential_revoked` events. Detail paths are configurable for redaction (by default tool
  arguments and policy reasons, which can quote a shell command) and hashing (lease
  accessors). Delivery is at least once from the Postgres audit trail: a cursor per
  destination in `cursors` (a new destination starts at the newest audit id unless
  `FLEET_SIEM_START=earliest`), claimed with `SELECT ... FOR UPDATE SKIP LOCKED` so control
  replicas never export the same pass twice, advanced only after the collector answers 2xx.
  A collector that is down holds the cursor and the exporter backs off; an audit id gap (an
  insert still committing) stops a pass until it has been open for a grace period. A batch
  repeats only when a pass delivered and then could not store its cursor; the audit id lets
  the collector drop it. HTTP NDJSON fits the collectors in common use (Vector, Fluent Bit,
  Logstash, an OpenTelemetry Collector webhook receiver) and keeps the delivery result
  visible to the exporter, which an OTLP log batch processor would not.
- Metrics: runs by status, duration, turns, cost, tool error rates, approval latency, sandbox
  start latency, provider error and fallback rates, budget exhaustion count.
- Logs: structured, with run ID, turn, tool call ID on every line.
- Web UI: run list and search, transcript viewer with tool call expansion, cost breakdown,
  approvals inbox, agent catalog with versions and trigger bindings, team spend.
- Agent catalog (`/ui/agents`), for finding agents without reading the agents repo. The
  index lists every active agent the user's teams may see, grouped by team, with search
  over name, description, owners, trigger types, tools, MCP servers and models (every
  term must match), and team, trigger-type and tool filters. Each row shows the
  description and owners, the active bundle, an active canary (percent and candidate),
  the trigger types, the tools and servers, the newest run (status and time, linking to
  its run page) and the ledger spend of the last 30 days. Loading it takes a fixed number
  of queries however many agents there are: the active versions, the active rollouts,
  the newest run per active agent (one query with a correlated `LIMIT 1` per agent on the
  `runs (team, name, started_at, run_id)` index, so it reads one index entry per agent
  however many runs there are) and the spend per agent (one grouped `SUM` of integer micro-USD); search and filters run
  in memory over the plans already loaded. The agent page reads the active plan: the
  description and owners (`metadata.description`, else agent.md's `summary`, and
  `metadata.owners`, which the resolver copies into the plan for this page only), the
  agent.md instructions and skills, each trigger with its settings, the models with
  aliases expanded by the platform model config, every tool with its source, server, risk
  and pinned arguments, the MCP servers with their read and write bindings, the shell policy, the
  credentials by name, engine, role, TTL and approval gate, the OpenAPPA mode and trust
  lowering, budget, quotas and approvals, and the subagents it may spawn (linked). Below
  that come the version history, every rollout with its outcome, an active canary with
  Promote and Roll back, spend, and recent runs. Nothing on it is a secret: credential
  paths, targets and injected values are never shown, MCP server environments are left
  out, and trigger settings and pinned arguments pass through `Fleet::Redaction` with URL
  user-info removed. Both pages are scoped to the user's teams exactly like run pages
  (another team's agent page is a 403).
- Live investigation view (the run page). While a run is active
  the page shows the model's text as it writes it, each tool call with its arguments,
  status and the start of its result (collapsed, through `Fleet::Redaction`), status
  changes (approval and human waits), subagents as they start (linked), and a findings
  panel (`report_findings`, §9.5: status, root cause with confidence, hypotheses confirmed
  first and ruled out struck through, action items by kind and priority, timeline,
  history) that reloads whenever the agent reports. A finished run renders from the
  transcript and its last findings, without the stream; the runs list shows each run's
  findings status and root cause.
  - **Stream log.** `run_stream_events` is an append-only table: `(run_id, seq)` unique,
    `kind`, `attempt`, `dedupe_key`, JSON `payload`, `created_at_ms`. Kinds: `turn_started`,
    `text_delta`, `turn_completed`, `attempt_abandoned` (the brain), `tool_call_started`,
    `tool_result`, `findings_updated`, `subagent_started`, `run_status` (activities on the
    workflow's behalf; workflow code never writes). An append takes the run's
    `run_stream_heads` row lock, reads the last seq, inserts and commits, so writers of one
    run (a retried call racing a zombie attempt, the workflow's activities) get seqs in
    commit order and a reader that has seen seq n has seen every seq below it. Workflow-side
    events carry a dedupe key (the tool call's idempotency key and status, the findings
    key, the child run, the status activity), so activity retries never write twice. A
    subagent streams under its own run id; the parent's stream links it.
  - **Batching.** The brain flushes text every 150 ms or 512 characters (StreamWriter, with a
    ticker thread so a pause in the model's output still flushes), a few inserts a second
    per active model call. Stream writes are best effort: a failure is logged and the call
    goes on, and `turn_completed` carries the final text, so the page shows the
    transcript's text for the turn even if deltas were lost.
  - **Attempts.** Brain events carry `<workflow run id>:<activity id>:<attempt>.<try>`. A new
    provider try within a call (a router fallback, the no-temperature retry) abandons the
    previous try; a retried activity first writes `attempt_abandoned` for the previous
    Temporal attempt, which is how a brain that died mid-stream is cleaned up (its
    heartbeat stops, the activity times out after 30s and is retried). The page drops an
    abandoned attempt's text and ignores anything a zombie attempt writes afterwards. The
    transcript remains the canonical record: the stream is for liveness.
  - **Delivery.** `GET /ui/runs/:id/stream` is Server-Sent Events: one frame per event with
    `id: <seq>` (consecutive text deltas of one attempt merged into one frame carrying the
    last seq), `retry: 1000`, an `end` event once the run is terminal and everything is
    sent (the status event is written before the status, so a terminal row means the log is
    complete), and a keepalive comment every 5s. It polls `seq > cursor` every 250 ms on the
    `(run_id, seq)` index, borrowing a database connection for each poll only. No LISTEN/
    NOTIFY: nothing depends on a process staying up. A browser reconnects with
    `Last-Event-ID` and resumes right after it, whether the brain, the Rails server or the
    browser restarted. Team scoping is the run page's (another team is a 403 before
    anything streams).
  - **Limits.** Each open stream holds a Puma thread (ActionController::Live) for at most
    five minutes, after which the browser reconnects. `FLEET_UI_MAX_STREAMS` caps open
    streams per process (default one below `RAILS_MAX_THREADS`, at least one); a request
    over the cap gets `retry: 3000` and an immediate close. Size `RAILS_MAX_THREADS` (and the
    database pool) for the number of people watching live runs, or run more replicas.
  - **Retention.** The reaper prunes stream rows of runs finished more than
    `FLEET_STREAM_RETENTION_HOURS` (72) ago, in bounded batches; findings and the transcript
    stay.
  - **Front end.** Server-rendered ERB with Turbo (frames only; Drive is off) and one
    Stimulus controller (`run_stream_controller.js`) through importmap, vendored from the
    gems. All text is inserted with `textContent`.
- Temporal UI remains available to platform operators for low-level debugging.

## 18. Platform repository layout (this repo)

One Ruby application with one load path. Components are namespaces under `lib/fleet`, so
a single Gemfile, Sorbet config, and coverage threshold apply to everything. Deployable
units differ only in their entrypoint under `bin/`. The platform processes share one image
and the sandbox has its own:

- **`ghcr.io/fleet/platform:<version or commit>`**, from
  `deploy/images/platform/Containerfile`, built with `bundle exec rake image:build`. The
  command picks the role: `bin/rails server -b 0.0.0.0 -p 3000` (control plane: gateway,
  API, UI, `/mcp` mounts; the default), `bin/fleet-brain`, `bin/fleet-control`, and
  `bin/rails db:migrate` as the migration job. The server's health check is `GET /healthz`
  on 3000. Each worker's is `GET /healthz` on `FLEET_HEALTH_PORT` (8081), served only while
  the worker is connected and polling. The image is multi-stage, with a base pinned by
  digest, the production bundle only, precompiled assets, uid 1000, tini as PID 1, and
  kubectl verified by sha256. It runs with a read-only root filesystem and a tmpfs `/tmp`,
  and no secrets are baked in. The full contract is in deploy/platform/README.md, "Platform
  image".
- **`ghcr.io/fleet/sandbox-base`**, from `sandbox/images/base/Containerfile`
  (`rake image:sandbox`), with `bin/fleet-sandbox` as its entrypoint (§9.1). It has no
  Rails (ADR-0009).

The platform image lives under `deploy/` because it is what the platform's operators deploy
(the chart in `deploy/charts/fleet` consumes it). `sandbox/images/` holds only the images
that agents run in. Both build from the repository root, and `.containerignore` keeps specs,
docs, coverage, `tmp/` and Sorbet RBIs out of the context.

```
fleet/
  app/, config/, db/    the Rails control plane: registry models, gateway/authority/API controllers,
                        /mcp/<name> mounts, migrations (ADR-0009)
  bin/                  entrypoints: rails, fleet (CLI), fleet-brain, fleet-control, fleet-sandbox
  lib/fleet/
    contracts.rb        typed structs shared across every boundary
    registry/           Store interface, MemoryStore, ActiveRecordStore (models in app/models)
    schema/             fleet/v1 Agent and Tool JSON Schema, loaders
    controller/         validate, bundle build, appa.toml generation, catalog
    gateway/            trigger normalization, launcher, auth helpers used by the Rails controllers
    workflows/          Temporal workflow definitions (AgentRunWorkflow, reaper, quota)
    brain/              LLM activities, model router, prompt layout + caching, cost
    control/            sandbox lifecycle, Vault, registry activities
    sandbox/            in-pod worker: MCP clients, shell, OpenAPPA hook client, run API
    mcp/                platform MCP servers (loki first)
    sdk/                Fleet::Tool for Ruby scripts; the Python package lives in sdk/python
    cli/                `fleet` subcommands
  sdk/python/           `fleet` Python package for scripts
  schemas/              published JSON Schema files (generated from lib/fleet/schema)
  sandbox/images/       Containerfile for the sandbox base image
  policies/             OPA policies and platform OpenAPPA policy
  examples/             example agents used in tests and docs
  deploy/
    charts/fleet/       Helm chart for the platform: web, brain, control, migration hook Job
    images/platform/    Containerfile of the platform image (server, brain, control, migrate)
    platform/           per-cluster platform values (a values file of the chart) and the env reference
    temporal/           values for the upstream Temporal chart, cert-manager certificates
  spike/                Phase 0 coverage spikes (kept in CI)
  docs/                 design doc, ADRs, author guide
```

**Deployment.** `deploy/charts/fleet` installs the platform from the one platform image,
the role chosen by its command: `web` (`bin/rails server`, the control plane, behind a
Service and an optional Ingress), `brain` and `control` (the Temporal workers), and
`bin/rails db:migrate` as a pre-install/pre-upgrade hook Job. Each runs with several
replicas, a PodDisruptionBudget and zone/node spread (§8.8a), non-root on a read-only root
with all capabilities dropped and seccomp `RuntimeDefault`, `/tmp` its only writable path,
and is probed on `/healthz`. `deploy/platform/values.yaml` stays the source of the
per-cluster facts: it is passed to the chart as a values file and mounted into web and
control as `FLEET_PLATFORM_VALUES`; the chart also takes the sandbox namespace and the
platform service accounts (names, IRSA role annotations, §10 "Platform identity") from it.
Non-secret environment comes from values per component; secrets only as references to keys
of existing Secrets, never as values. Control alone gets Kubernetes access: a Role in the
sandbox namespace with the verbs its kubectl calls need (pods, secrets, serviceaccounts and
networkpolicies: get, list, create, patch, delete; watch on pods), and the chart creates the
sandbox namespace (PodSecurity `restricted`) with a default-deny NetworkPolicy under the
per-run policies (§9.1). Temporal is deployed separately (`deploy/temporal`).

## 19. Phased delivery

Phases are ordered by dependency, not by calendar. Each phase ends when its exit criteria
are met.

**Phase 0, foundations.** Temporal self-hosted on the cluster with mTLS and the codec
server. Temporal Ruby SDK and RubyLLM coverage spike (§11.1). Sandbox runtime discovery with
`fleet doctor` (§9.1). Sorbet, linting, and CI baseline for the platform repo. Exit: ADRs
recording spike results and the runtime classes available per cluster.

**Phase 1, walking skeleton.** One agent end to end: `agent.yaml` schema and validator,
controller building bundles on merge, gateway with generic webhook and API triggers,
`AgentRunWorkflow` with brain and sandbox workers, one catalog MCP tool (Loki), the generated
`scripts` MCP server with one Python and one Ruby tool, `shell` with policy, the
`appa-runtime` sidecar wired into the tool path with a permissive generated policy in
`observe` mode, Vault run token with one dynamic Kubernetes credential, Anthropic as the
only provider, per-run budget, transcript storage, a minimal CLI. Exit: Alertmanager triage for one team in staging with a
replayable transcript.

**Phase 2, operational.** Slack bot with threads, `ask_human`, approvals, Alertmanager and
Grafana adapters with dedupe and resolve signaling, database triggers, the Notion write-up
server with the investigation template, OpenAPPA contracts
for every catalog tool with the Fleet authority and sanitizers bound and `appa replay`
tests in `fleet validate`, team quotas and ledger, multi-provider routing with aliases and fallbacks including a Triton endpoint,
compaction and continue-as-new, web UI for transcripts and costs, `fleet test` with
fixtures. Exit: first prod agent with read-only credentials.

**Phase 3, delegation and safety.** Subagents, taint-based approval escalation, AWS,
database, and GitHub credential engines, canary rollouts, replay evals, OTel traces, reaper
and orphan reconciliation hardening, SIEM export. Exit: first agent with an approval-gated
write action in prod.

**Phase 4, scale.** Queue triggers (SQS, §7.5; Kafka behind the same adapter later), MySQL and CDC database sources, per-step sandboxes, KServe v2
adapter for non-chat Triton models, central LLM gateway, memory beyond KV, agent catalog UI
for discovery, chargeback integration (§13 "Chargeback").

## 20. Decisions and open questions

### Decided in this draft

| Decision | Choice | Why |
|---|---|---|
| Execution engine | Temporal, one workflow per run, subagents as child workflows | Durability, signals, parent-close semantics, replay. |
| Where tool activities run | In a per-run sandbox pod that is itself a Temporal worker on a run-specific task queue | Isolation, clean credential custody, natural heartbeat and failure semantics. |
| Credential model | One Vault run token per run and, for platform tool services, a tool token as its child kept in the control plane; leases as children; revoke the run token at end | One revoke call cleans up everything, including leases the platform lost track of; tool service credentials never enter the sandbox. |
| Operational tools | API-backed platform tool services mounted in the control plane; the shell runs text tools only and gets no credentials (ADR-0011) | Policy on structured calls instead of command strings; nothing in the sandbox to exfiltrate; one base image. |
| Transcript location | Registry, not workflow state | Temporal history limits. |
| Agent interface | YAML plus Markdown plus optional scripts, via PR | Reviewable, diffable, testable. |
| Capability model | Default deny, explicit allowlists, intersection for subagents | Least privilege that holds under delegation. |
| Platform language | Ruby with Sorbet; RubyLLM for models | Thin LLM abstraction with a pricing registry; typed activity contracts; one language across controller, gateway, workers, and sandbox agent. |
| Temporal hosting | Self-hosted on Kubernetes | History, transcripts, and credential metadata stay in our network. |
| Agents repo | One repo for the organization | One CODEOWNERS, one policy set, one catalog. |
| Scripts | Exposed as MCP tools via a generated agent-local server; schemas from type hints and Sorbet sigs | One tool path for the model, policy, and audit; no hand-written JSON Schema. |
| Memory writes | No approval required | Memory is agent-owned, low-risk data; audited and visible in the UI. |
| Self-hosted inference | First-class provider in the router (Triton, vLLM, TGI, Ollama) | Provider independence includes our own GPUs. |
| Database triggers | Durable poller workflows with cursors; read-only by policy | Table state is a legitimate event source; polling is simple and safe to start with. |
| Queue triggers | SQS consumer threads in the control worker; the gateway admits each message and its answer decides delete, keep (DLQ), or hold | The queue already holds the durable state; one admission path for every source; at-least-once with event-id dedupe. |
| Information-flow control | OpenAPPA runtime as a per-sandbox sidecar; contracts generated from the tool catalog and agent YAML | Deterministic data-flow enforcement outside the model loop; replaces a hand-rolled taint flag; one policy per run avoids the shared-runtime constraint. |
| Taint escalation | The trust half of the OpenAPPA contracts, resolved into the plan; the runtime enforces it for an enforcing agent, the workflow for an observing one and for shell writes (§16) | One policy that Fleet and the runtime cannot read differently; nobody is asked twice; observe-mode agents, which are every agent during rollout, still escalate. |
| Sandbox filesystem | Read-only, enforced at the mount layer; tmpfs scratch only | An agent cannot alter its own prompt, scripts, or tools, and nothing it writes outlives the run. Keeps state in tool results where it is audited. |

### Open

1. **Sandbox runtime class.** Which strong-isolation `RuntimeClass` the cluster can run:
   gVisor, or Kata with Firecracker or another hypervisor. Depends on node OS, kernel, and
   whether nodes expose virtualization. Answered by `fleet doctor` in Phase 0; the design is
   the same either way.
2. **Slack delivery mode.** Events API if the gateway can be public behind the WAF; otherwise
   Socket Mode.
3. **Vault GitHub tokens.** Confirm whether an existing plugin meets our needs or whether we
   write a small broker.
4. **Approval identity.** Slack user IDs mapped to the IdP; need a source of truth for
   "who is in `@payments-oncall` right now" (likely PagerDuty schedule for on-call groups).
5. **Judge model for evals.** Which alias, and whether rubric scores ever gate a merge.
6. **Triton protocol per model.** OpenAI-compatible frontend where the inference team
   deploys it; KServe v2 adapter otherwise. Needs the inference team's backend inventory.
7. **Database trigger sources beyond polling.** When, if ever, a table justifies CDC.
8. **OpenAPPA authority latency.** Resolved (2026-11-04): v0.38.1 has no deferred
   answer, but every non-2xx from a URL authority is "no answer" and leaves the offer
   standing (ADR-0008 appendix), so the gateway answers an undecided consult at once with
   409 and the request id, the remedy call returns to the workflow as awaiting that
   approval, and the workflow waits durably (`waiting_approval`, the plan's timeout
   policy). The decision is signaled to the workflow, which executes the offer again and
   is answered from the decided request. No upstream change or `hitl` authority needed.
9. **Shared OpenAPPA host.** Whether to build a Rust multi-policy host so one runtime per
   node replaces one sidecar per run, once sidecar overhead is measured.
10. **Shell network namespace.** Resolved (2026-11-13): in kubernetes sandboxes each shell
    command runs in its own network namespace (§9.3). Open: which seccomp profile or
    runtime each cluster uses so `unshare` is allowed for the non-root sandbox user.
11. **GitHub for tool services.** Resolved (2026-11-13): the `github` tool service mints
    through the broker for the run (§10), read-only for reads, revoked at teardown. Open:
    GitHub's per-installation rate limit is shared by every run of the platform's app.
12. **Mount capacity.** Every tool service call now passes through the control plane;
    mount capacity, per-run rate limits and the per-process lease cache need sizing
    (ADR-0011 consequences).

## 21. Risks

| Risk | Mitigation |
|---|---|
| Temporal Ruby SDK lacks an API we rely on | Coverage spike before building on it; shared Rust core means gaps are API surface we can wrap or contribute upstream. |
| Cluster offers no strong-isolation RuntimeClass | `fleet doctor` discovery in Phase 0; policy refuses `strong` agents rather than downgrading; dedicated node pool with Kata or gVisor if needed. |
| OpenAPPA is pre-1.0 and changes its wire and config formats between minors | Pin CLI and runtime image per platform release; isolate the hook client in one module; `appa replay` tests catch policy-semantics changes; `observe` mode for rollout. |
| Sidecar per run adds startup latency and memory | Measure in Phase 1; warm sandbox pool includes the sidecar; shared host as the fallback (open question 9). |
| Database poller overloads a production table | Read-only roles, statement timeouts, row limits, interval floors, and read replicas as the default target. |
| Sandbox start latency makes Slack interactions feel slow | Warm pool of base sandboxes per zone; attach run identity at claim time. |
| History growth or payload limits hit in long runs | Transcript offloading, continue-as-new, replay tests on recorded long runs. |
| Prompt injection via logs or tickets drives a mutating action | Default approval on writes, taint escalation, argument-specific approvals, audit. |
| Runaway cost from a flapping alert | Gateway dedupe and circuit breaker, quota reservations, platform daily cap. |
| Credential sprawl in static KV | PR labeling and required platform review for KV; dynamic engines preferred in docs and templates. |
| Agent authors route around policy with scripts | Scripts run under the same credential and egress rules; they cannot call the LLM or Vault beyond declared names. |
| Non-idempotent tool re-executed after a crash | Idempotency keys, started/finished markers, `UNKNOWN_OUTCOME` returned to the model, `maximum_attempts: 1` on writes. |
