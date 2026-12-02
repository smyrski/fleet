# ADR-0011: Operational tools are API-backed MCP services; the shell holds no credentials

- **Status:** Accepted
- **Date:** 2026-11-13

## Context

Agents reach infrastructure today mostly through CLIs in the sandbox (design §9.1, §9.3):
`kubectl`, `aws`, `gh`, `psql` and friends are baked into per-CLI-set sandbox images, the
model calls them through one `shell` tool, `cli.policy` matches command strings, and the
credentials bound to a CLI are rendered into the sandbox as environment variables or files.
Three problems follow.

1. **Policy on command strings is brittle.** Pipes, `$(...)`, `--kubeconfig`, `-o
   jsonpath=...`, aliases and `xargs` all have to be anticipated by a pattern matcher. The
   per-segment check in §9.3 catches the obvious cases, not the clever ones, and approval
   rules for shell commands keep getting awkward.
2. **Credentials sit in the sandbox.** Whatever the model runs can read them. Egress policy
   and the isolation runtime are the only things between a leased credential and a
   prompt-injected exfiltration.
3. **Information-flow control needs to know what a call does.** OpenAPPA contracts (ADR-0008)
   give a tool a precise effect (`mutate`), trust and audience. A shell command can do
   anything, so it gets the least precise contract.

There is also a packaging cost: one sandbox image per unique CLI set (§9.1), each pinned,
checksummed and rebuilt. That has not been built, and would have to be.

Wrapping CLIs in MCP servers fixes the policy surface but keeps a binary and a parser in the
loop. The services the CLIs talk to (the Kubernetes API, Prometheus, GitHub, PagerDuty,
Postgres, AWS) all have APIs whose calls are already structured: a verb on a resource in a
namespace, a service operation, a method on an endpoint. Those map one to one onto
Kubernetes RBAC, IAM actions and GitHub App permissions.

The Loki server (`lib/fleet/mcp/loki.rb`) already works this way.

## Decision

### 1. Operational tools are platform MCP services that call APIs directly

Each service gets one platform MCP server in the tool catalog, mounted in the control plane
at `/mcp/<name>` (ADR-0009), that calls the upstream API itself. No CLI binary is involved.
Each server offers:

- **Curated tools** for the operations agents use all the time, with compact,
  model-friendly output: trimmed fields, lists as rows, summaries in place of raw JSON.
- **One generic tool per service** (`request` or `call`) for the long tail. It is off unless
  the agent's YAML allowlists what it may do: Kubernetes verbs and resources, AWS
  operations, GitHub methods and paths. Writes through it default to requiring approval.

Every tool declares a risk: `read` runs freely, `write` requires approval unless the agent
opts out, and `destructive` always requires approval (§9.2). Every tool has an OpenAPPA
contract (ADR-0008): read tools mark their output untrusted, and write tools declare the
`mutate` effect. Every tool caps its output.

Agents can pin scope parameters per server through `constraints_schema` (§9.2): namespaces,
repositories, databases, PagerDuty services, AWS accounts and regions.

### 2. The catalog

Build order follows the alert-triage path first.

**Kubernetes (`kubernetes`)**: cluster state only. Application logs come from Loki; there
is no pod-logs tool, not even a `--previous` fallback, until triage runs show agents need it.

| Tool | Risk | Returns or does |
|---|---|---|
| `get` | read | Compact list or object for a kind, namespace, and name or label selector |
| `describe` | read | An object with its events and owner chain; for workloads, also their ReplicaSets and pod summary |
| `events` | read | Events for a namespace or one object, with a since filter, warnings only by default |
| `pod_status` | read | Phase, readiness, restarts, waiting reason, last termination reason and exit code |
| `rollout_status` | read | Revisions, progress, conditions, current revision |
| `node_status` | read | Conditions, pressure, taints, allocatable vs requested |
| `top` | read | CPU and memory for pods or nodes (metrics-server) |
| `scale` | write | Set a workload's replicas |
| `rollout_restart` | write | Rolling restart of a workload |
| `rollout_undo` | write | Roll a workload back to a revision or the previous one |
| `cordon`, `uncordon` | write | Mark a node unschedulable or schedulable |
| `delete_pod` | destructive | Delete one stuck pod |
| `drain` | destructive | Cordon a node and evict its pods |
| `request` | by verb | Generic call on an allowlisted verb and resource |

**Prometheus (`prometheus`)**: read only. `query` (instant), `query_range`, `alerts`
(firing now), `rules`, `targets` (scrape health), `series` (series and label discovery).

**Loki (`loki`)**: exists. Adds `labels` (label names) and `series`.

**PagerDuty (`pagerduty`)**

| Tool | Risk |
|---|---|
| `incidents` (list, filtered by service, status, urgency, time) | read |
| `incident` (one incident with its alerts, assignments and timeline) | read |
| `oncall` (who is on call for a service or escalation policy now) | read |
| `services` (service and integration lookup) | read |
| `change_events` (recent deploys and changes on a service) | read |
| `add_note` | write |
| `acknowledge` | write |
| `reassign`, `escalate` | write |
| `resolve` | write, always requires approval |
| `create_incident` | write, always requires approval |

**GitHub (`github`)**: through the existing GitHub App broker (§10).

| Tool | Risk |
|---|---|
| `get_pr`, `list_prs`, `pr_diff`, `list_commits`, `compare` | read |
| `get_file`, `search_code` | read |
| `list_workflow_runs`, `get_check_runs` | read |
| `get_issue`, `list_issues` | read |
| `comment`, `create_issue`, `add_labels` | write |
| `create_pr` (branch, commit files, open the PR in one call) | write |
| `rerun_workflow` | write |
| `merge_pr` | destructive |
| `request` (REST, allowlisted methods and paths) | by method |

**Postgres (`postgres`)**: through the database engine's per-run user (§10).

| Tool | Risk |
|---|---|
| `query`: read-only transaction, statement timeout, row cap | read |
| `explain`: no ANALYZE | read |
| `tables`, `describe_table` | read |
| `activity`, `locks` (who blocks whom), `slow_queries` (`pg_stat_statements`), `replication` (lag) | read |
| `cancel_backend` | write |
| `terminate_backend` | destructive |
| `execute`: data-changing SQL | write, always requires approval |

**AWS (`aws`)**: through the AWS engine (STS, §10).

| Tool | Risk |
|---|---|
| `cloudwatch_metrics`, `cloudwatch_alarms` | read |
| `describe`: EC2 instances, RDS instances, ECS services, Auto Scaling groups, load balancer target health | read |
| `cloudtrail_events` | read |
| `health_events` (AWS Health) | read |
| `set_desired_capacity` (Auto Scaling group) | write |
| `call` (allowlisted operations; Describe, List and Get count as read) | by operation |

### 3. Tool services hold the upstream credential; the sandbox does not

This supersedes ADR-0010 for the platform servers in this catalog. ADR-0010 still applies to
any other MCP server a team binds a credential to.

- When control issues the run's Vault token, it also issues a **tool token**: a child of the
  run token whose policy grants only the lease paths of credentials bound to platform tool
  services. The run token handed to the sandbox no longer grants those paths. Both die with
  the run token, so principle 1 of §10 (one revoke cleans up everything) holds unchanged.
- The tool token is kept in the control plane, keyed by run, and never leaves it. A tool
  service leases the bound credential with it at first use (§10 principle 2) and uses it for
  that run only.
- The sandbox calls a mount with a run-scoped bearer token that control mints at sandbox
  start and revokes at teardown. The server resolves that token to the run, reads the run's
  plan for its credential bindings and pinned constraints, and refuses calls outside them.
- A catalog entry may bind a different credential to its write tools than to its read tools
  (e.g. `k8s-payments-ro` for reads, `k8s-payments-rollback` for `rollout_undo`). An
  approval-gated credential is leased only for a call whose approval the server finds
  recorded in the registry for that run and tool call. The sandbox's word is not enough.

### 4. The shell keeps no credentials

`shell` remains for text work on tool output: `jq`, `yq`, `grep`, `sed`, `awk`, `sort`,
`base64`, `date`. It receives no credentials, has no network egress by default, and can be
turned off per agent. CLI credential binding (§9.3, `tools.cli.credentials`) is removed. Per-CLI-set sandbox images and the `toolsets/`
directory are not built: every sandbox uses the base image.

Nothing is in production, so this replaces the CLI path outright, with no compatibility
period. `examples/k8s-alert-triage` moves from `kubectl` to the `kubernetes` and
`prometheus` tools.

### 5. PagerDuty is also a trigger source

PagerDuty v3 webhooks start runs through a gateway adapter (§7), next to Alertmanager and
Grafana: `POST /webhooks/pagerduty/:team/:agent`, with the `X-PagerDuty-Signature` HMAC
verified against the subscription's secret. An agent filters which events start a run
(event types such as `incident.triggered`, plus services and urgencies). The dedupe key is
the incident id, so one incident starts at most one open run. Later events for the same
incident (`incident.acknowledged`, `incident.resolved`, `incident.annotated`) are delivered
to the running workflow as `trigger_update` signals, the same way a resolved Alertmanager
alert is. An incident with `urgency: high` maps to `priority: critical` (§13). The trigger
and the `pagerduty` tool server are bound separately, so an agent can have either without the
other.

### 6. Not decided here

- **Grafana.** Dashboards hold curated PromQL for each service, which could help an agent
  find the right query. Deferred: Prometheus' `series`, `rules` and `alerts` cover discovery
  for now. Revisit with a small read-only server (dashboard search, a panel's queries,
  annotations) if triage runs show agents struggling to find the right metrics.

## Consequences

- Policy becomes exact. Allow, approval and deny rules apply to a verb on a resource, an
  operation or an endpoint, not a string. They line up with the RBAC, IAM and App
  permissions behind each credential, and every write tool has a precise OpenAPPA contract.
- Upstream credentials never enter the sandbox. A prompt-injected command has nothing to
  exfiltrate, and egress policy stops being the main defence of a lease.
- Sandbox packaging shrinks to the base image, and there is no CLI version matrix to pin.
- We now own a client and output shaping for each service. Conveniences the CLIs provided
  (`kubectl describe` combining several calls, `rollout status`) have to be written as
  tools. The long tail falls to the generic `request`/`call` tools, which are less fluent
  for a model than a CLI it has seen a million times; tool descriptions have to carry that.
- Every tool call is one more network hop (sandbox → control plane → upstream API), and the
  control plane now carries tool traffic. Mount capacity and per-run rate limits need
  sizing.
- The control plane holds a tool token per active run, so it becomes a more sensitive
  component. The tokens must stay out of logs, transcripts, activity payloads and Temporal
  history, as credentials already do (§10 principle 3).
- The Kubernetes engine's open Phase 3 item (no `namespace` on the credential) blocks the
  `kubernetes` server against real Vault, so it is fixed first.
- To do:
  - Rewrite design §9.1, §9.2, §9.3 and §10 to match.
  - Implement the tool token and the run-scoped mount token in control.
  - Build the PagerDuty trigger adapter, and the servers in the order Kubernetes, Prometheus, PagerDuty, GitHub, Postgres, AWS,
    each with an e2e spec against podman compose with a fake of the upstream API.
  - Port `examples/k8s-alert-triage` and the author guide.
