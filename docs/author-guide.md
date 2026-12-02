# Fleet agent author guide

This is what you need to ship an agent. Everything else (durability, credentials, sandboxing,
cost tracking, approvals) is the platform's job.

## 1. Create the directory

```
agents/<your-team>/<agent-name>/
  agent.yaml        # what the agent may do, what triggers it, what it may spend
  agent.md          # its instructions
  skills/           # optional reference material loaded on demand
  scripts/          # optional deterministic helpers (Python or Ruby)
  tests/
    cases/          # fixture-driven run tests (fleet test)
    fixtures/       # payloads and tool outputs the cases reference by file name
    policy/         # information-flow replay tests (appa replay)
```

Run `fleet validate agents/<team>/<name>` and `fleet test agents/<team>/<name>` locally
before opening a PR. CI runs the same checks.

## 2. Write `agent.md`

Front matter plus Markdown. Write it like a runbook for a careful new teammate: what the
agent is for, the procedure to follow, what good output looks like, when to stop and ask.

```markdown
---
name: k8s-alert-triage
summary: Triage Kubernetes alerts for payments services.
---

You are an SRE triage assistant for the payments team.

## Procedure
1. Identify the failing workload from the alert labels.
2. Pull the last 200 log lines with the Loki tool ...
```

Keep it stable. The platform caches the prompt prefix, so a prompt that changes every run
costs more. Put run-specific facts in the trigger payload, not in `agent.md`.

The platform appends its own preamble: how tools work, how to ask for approval, how to
finish, and a warning that tool output is untrusted. You do not write those parts.

## 3. Declare capabilities in `agent.yaml`

The full example is in the design doc (§5.3). The parts you will touch most:

| Block | What it controls |
|---|---|
| `metadata.description`, `metadata.owners` | What people see in the web UI's agent catalog (`/ui/agents`), where others find your agent by searching. Write the description for someone who has never seen the agent; without one the catalog shows agent.md's `summary`. |
| `spec.model` | Which model alias to use (`default-smart`, `default-fast`) and fallbacks. Prefer aliases. |
| `spec.triggers` | What starts a run: `alertmanager`, `grafana`, `pagerduty`, `slack`, `schedule`, `database`, `queue`, `api`. For alert sources, `on_resolve: signal` (the default) tells the running agent its alert resolved; `ignore` drops resolves. A `queue` trigger consumes an Amazon SQS queue; see [Queue triggers](#queue-triggers). A `pagerduty` trigger runs on PagerDuty incidents; see [PagerDuty triggers](#pagerduty-triggers). |
| `spec.tools.mcp` | Catalog tools, with an `allow` list of specific tools, `constraints` that pin arguments, and `credentials` naming the declared credentials the server uses (one per engine the catalog entry needs; nothing is matched by engine alone, see design §9.2). Platform tool services (`loki`, `notion`, `pagerduty`, `kubernetes`, and `prometheus`, `github`, `postgres`, `aws` as they land) lease those credentials themselves in the control plane, so they never enter your sandbox; they may take `credentials: { read: [...], write: [...] }` to give write and destructive tools a different credential, and an approval-gated credential can only be in `write`. See [Platform tool services](#platform-tool-services). |
| `spec.tools.cli` | The `shell` tool, for text work on other tools' output: `commands` lists text tools (`jq`, `yq`, `grep`, `sed`, `awk`, `sort`, `base64`, `date`, ...; the full list is `Contracts::ShellCommands::TEXT_TOOLS`), and `policy.allow / require_approval / deny` regexes match each pipeline segment (default deny). The shell gets no credentials and no environment beyond `PATH`, `HOME`, `TMPDIR` and `LANG`; it cannot reach your services. Listing `kubectl` (or any other non-text tool) fails `fleet validate` with `kubectl is not a text tool; ...`; use the platform tool service instead. Omit `cli` to turn the shell off. See design §9.3. |
| `spec.tools.scripts` | Your scripts, exposed to the model as tools, each with the `credentials` it receives as environment variables (never an approval-gated one). |
| `spec.credentials` | What the agent may obtain from Vault, by engine and role. A `kv` credential's `path` is `<mount>/<path>` as `vault kv get` takes it (`secret/fleet/team/name`, never `secret/data/...`). `kubernetes`, `aws` and `database` take a Vault `role`; `kubernetes` also names the `namespace` Vault issues its service account token in (required) and may name its `cluster` (a name in the platform's cluster config; default `default`); `aws` may name a `region` and keeps `ttl` within 15m to 1h (STS); a `database` credential bound to a server or script names a credential-free `target` (`postgres://host:port/db?sslmode=require`) and a script gets `PG*` variables; `github` names `repos` (`owner/name`, one owner) and repository `permissions` (`read`/`write`), and a script gets a token scoped to exactly those (`GH_TOKEN`, `GITHUB_TOKEN`). `require_approval: true` credentials can only be bound to a platform tool service's `write` list. Reviewed by the platform team. |
| `spec.budget` | Hard caps per run. `quotas` caps across runs. Dollar amounts (`max_usd`, `daily_usd`, `monthly_usd`) take at most six decimal places; the platform stores them as integer micro-USD, so `0.0000001` is rejected rather than rounded. |
| `spec.approvals` | Who can approve gated actions and how long to wait. |
| `spec.policy` | Information-flow policy: who may receive what the agent reads. Start in `observe`. |

### Platform tool services

Operational tools are platform tool services (ADR-0011): MCP servers mounted in the control
plane that call the service API themselves. You bind them credentials by name like any
catalog entry, and they lease them at first use with your run's tool token, so the
credential is never in your sandbox, your shell or your scripts.

```yaml
tools:
  mcp:
    - ref: loki
      allow: [query, label_values]
      constraints:
        query: { tenant: payments }       # pinned: the service refuses any other tenant
      credentials: [loki-token]           # every tool
    - ref: kubernetes
      allow: [get, describe, events, rollout_undo]
      constraints:
        "*": { namespace: payments }
      credentials:
        read: [k8s-payments-ro]           # read tools
        write: [k8s-payments-rollback]    # write and destructive tools
credentials:
  - name: k8s-payments-ro
    engine: kubernetes
    role: payments-readonly
    namespace: payments                   # required for kubernetes credentials
  - name: k8s-payments-rollback
    engine: kubernetes
    role: payments-rollback
    namespace: payments
    require_approval: true                # only allowed in a `write` list
```

A write tool needs an approval unless you list it under `policy_exceptions`; a destructive
one always does. An approval-gated credential is leased only for the one call a person
approved: the service checks the registry for that call, its arguments included. The
service also checks every call against your plan, so a pinned constraint holds whatever the
sandbox sends. A team catalog server (`tools/<name>/` in your agents repo) is not a tool
service: it takes one credential list, never a gated credential, and the sandbox hands it the
credential (design §9.2).

`examples/k8s-alert-triage` uses the `kubernetes` service this way: it reads with
`k8s-payments-ro`, and its `rollout_undo` waits for `@payments-oncall` and runs with
`k8s-payments-rollback`, leased for that one approved call.

### Kubernetes tools

The `kubernetes` service (ADR-0011 §2) calls the cluster's API directly with your
credential's service account token; what it can do is exactly what that account's RBAC
allows (deploy/platform/README.md lists the verbs each tool needs). There is no pod logs
tool: read application logs from `loki`.

| Tool | Risk | What it gives the model |
|---|---|---|
| `get` | read | A table of a kind (`pods`, `deploy`, `Deployment`, `cm`, ...) narrowed by `label_selector` / `field_selector`, or one object as trimmed YAML. Unknown kinds: give the plural and `api_version`. |
| `describe` | read | The object, its owner chain (pod -> ReplicaSet -> Deployment), its events, and for workloads their ReplicaSets or revisions and a pod summary |
| `events` | read | Warnings (or `all: true`) for a namespace or one `kind`/`name`, newer than `since` (default `1h`) |
| `pod_status` | read | Phase, readiness, restarts, each container's waiting reason and last termination (OOMKilled, exit 137) |
| `rollout_status` | read | Whether a rollout finished, conditions, current revision, the revisions `rollout_undo` can go back to |
| `node_status`, `top` | read | Node conditions, taints, allocatable vs requested; current CPU/memory from metrics-server |
| `scale`, `rollout_restart`, `rollout_undo`, `cordon`, `uncordon` | write | Approved changes; `scale` takes an absolute count, `rollout_undo` a `to_revision` (or the previous one) |
| `delete_pod`, `drain` | destructive | Always approved. Pass `delete_pod` the pod's `uid` from `pod_status` so a replacement is never deleted; `drain` evicts through PodDisruptionBudgets and skips DaemonSet pods |
| `request` | write | Any API call you allowlist (below) |

Every write needs a person, even one you list under `policy_exceptions`: its contract
requires trusted data and every run starts untrusted (ADR-0012). Secret values are never
returned by any tool, only key names and sizes.

**Pins.** `constraints: { "*": { namespace: payments } }` confines every tool to one
namespace; a list (`namespace: [payments, checkout]`) lets the model choose among them. With
namespaces pinned, cluster-scoped kinds (`get nodes`) and listings across namespaces are
refused, and `drain` refuses a node running pods outside them; node tools you allow
(`node_status`, `cordon`) still work, limited by RBAC. `cluster: <name>` must match your
credential's cluster.

**Allowlisting `request`.** The generic tool is off until you give it an allowlist, as its
`allow` constraint, resource => verbs (`get`, `list`, `create`, `update`, `patch`, `delete`,
or `*`):

```yaml
    - ref: kubernetes
      allow: [get, request]
      constraints:
        "*": { namespace: payments }
        request:
          allow:
            configmaps: [get, list]
            horizontalpodautoscalers.autoscaling: [get, patch]   # plural.group outside the core group
```

`request` is a write, so each call waits for approval. List it under `policy_exceptions` if
you only allowlist `get` and `list`: then it runs freely and the service refuses any other
verb, because writes through it always need a person.

**Metrics with `prometheus`.** Read only: `query` (instant), `query_range`, `alerts` (firing
now; `state: pending` or `all` on request), `rules`, `targets` (scrape health) and `series`
(series, label names or one label's values, to find what to query). Bind a kv credential
whose secret holds `token` (bearer) or `username` and `password` (basic auth), or none for a
Prometheus without auth. Pin `matcher` to keep the agent inside one namespace:

```yaml
    - ref: prometheus
      allow: [query, query_range, alerts, targets, series]
      constraints:
        "*": { matcher: 'namespace="payments"' }   # every selector must carry it
      credentials: [prometheus-token]              # optional
```

With `matcher` pinned the service refuses any query with a selector that lacks that exact
equality matcher (`up` is refused, `up{namespace="payments"}` runs; a regex or `!=` does not
count), filters alerts and targets by it, and scopes label discovery to it. It narrows what
the agent reads; Prometheus has no per-series access control, so it is not a security
boundary, and a recording rule aggregated across namespaces (no namespace label) is refused.
Results are compact (one row per series; range values on the step grid, `-` for no sample),
a range query keeps at most 250 points per series (the step is widened and the output says
so), output is capped at 32KB, and a PromQL error comes back as a tool error with
Prometheus' message. Tell the model to aggregate (`sum by`, `topk`) when many series match.
`tenant` (X-Scope-OrgID) can be pinned the same way for Mimir, Thanos or Cortex.

Loki also has `labels` (label names in a range) and `series` (the streams matching
selectors) for finding what to query before pulling lines.

### Postgres tools

The `postgres` service (ADR-0011 §2) connects to your database as the run's own database
user, which Vault's database engine creates for the run and drops when it ends (design §10).
There is no `psql`. The credential names a credential-free `target`, whose host must be one
the platform allows (`FLEET_PG_HOSTS`). Bind a read-only role to reads and a separate role to
writes:

```yaml
    - ref: postgres
      allow: [query, explain, tables, describe_table, activity, locks, slow_queries, replication,
              cancel_backend, terminate_backend]
      constraints:
        "*": { target: "orders-db.internal:5432/orders", schema: public }
      credentials:
        read: [orders-db-ro]
        write: [orders-db-ops]
credentials:
  - name: orders-db-ro
    engine: database
    role: orders-readonly
    target: postgres://orders-db.internal:5432/orders?sslmode=verify-full
  - name: orders-db-ops
    engine: database
    role: orders-ops
    target: postgres://orders-db.internal:5432/orders?sslmode=verify-full
    require_approval: true
```

| Tool | Risk | What it gives the model |
|---|---|---|
| `query` | read | One `SELECT`, `WITH`, `VALUES`, `TABLE` or `SHOW` statement: a header, then rows as tab-separated text exactly as Postgres printed it (`\N` is NULL), at most `max_rows` (default 100, up to 1000) and a count of the rest |
| `explain` | read | The plan (`EXPLAIN`, text format) without running the statement; `ANALYZE` is refused |
| `tables`, `describe_table` | read | Tables and views with approximate rows and size; one table's columns, indexes, constraints |
| `activity` | read | Sessions in the database, oldest transaction first, with `pid`, `backend_start` and `query_start` |
| `locks` | read | Who blocks whom, as a tree from each blocking session |
| `slow_queries` | read | Top statements by total or mean time or calls from `pg_stat_statements`; says so when it is not installed |
| `replication` | read | Standbys' lag and slots' retained WAL on a primary; replay delay on a replica |
| `cancel_backend` | write | Cancel one session's query; needs the `pid`, `backend_start` and `query_start` from `activity` or `locks` |
| `terminate_backend` | destructive | End one session; needs its `pid` and `backend_start`. Always approved |
| `execute` | destructive (a write that is always approved) | One data-changing statement in its own transaction, committed: command tag, rows affected, `RETURNING` rows |

**Read-only does not depend on parsing your SQL.** Every read runs in a `READ ONLY`
transaction with a statement timeout and is always rolled back, one statement per call
(the extended query protocol refuses several), and the read role should be read-only in
the database too (below). The service also refuses the obvious cheaply: `query` takes only
the statement kinds above, `explain` refuses `ANALYZE`, `execute` refuses transaction
control (`BEGIN`, `COMMIT`, `SET`, ...). Rows, query texts and comments are data your
applications wrote, so every read lowers the run's trust.

**Writes and repeats.** `cancel_backend` and `terminate_backend` signal a session only while
it is the one the model saw: the same `pid` and `backend_start` (and, to cancel, the same
running query by `query_start`), checked and signalled in one statement. If the session
ended or the pid was reused, nothing is done and the answer says why, so a repeated call is
harmless. `execute` runs at most once per approval: the platform records the approved
call's result and a retry gets it back. The service creates nothing in your database to
recognise its own earlier commit, so in the narrow window where the control plane fails
after the commit and before recording it, a retry runs the statement again. Write
`execute` SQL that is harmless to run twice: a `WHERE` that no longer matches once applied
(`UPDATE orders SET state = 'void' WHERE id = 42 AND state = 'open'`), `ON CONFLICT DO
NOTHING`.

**Pins.** `target` must match the bound credential's target (written as a URL or
`host:port/db`; a list makes it an enum). `schema` (a name, or a list) keeps `tables` and
`describe_table` inside it and is the `search_path` of `query`, `explain` and `execute`; it
narrows what the agent looks at, while the role's grants are the access control.

**Vault database roles.** The platform team configures them (`database/roles/<role>`); these
are the recommended creation statements. The read role (Postgres 14 or later):

```sql
CREATE ROLE "{{name}}" WITH LOGIN PASSWORD '{{password}}' VALID UNTIL '{{expiration}}';
GRANT pg_read_all_data TO "{{name}}";          -- or GRANT SELECT on the schemas it may read
GRANT pg_monitor TO "{{name}}";                -- activity, locks, slow_queries, replication in full
ALTER ROLE "{{name}}" SET default_transaction_read_only = on;
```

The write role, for `cancel_backend`, `terminate_backend` and `execute`, with only the data
changes the agent's runbook needs:

```sql
CREATE ROLE "{{name}}" WITH LOGIN PASSWORD '{{password}}' VALID UNTIL '{{expiration}}';
GRANT pg_signal_backend TO "{{name}}";         -- cancel and terminate other roles' sessions
GRANT pg_read_all_stats TO "{{name}}";         -- see whose sessions they are (backend_start)
GRANT SELECT, UPDATE ON orders TO "{{name}}";  -- what execute may change, nothing more
```

`pg_signal_backend` cannot signal a superuser's session. Without `pg_read_all_stats` the write
role cannot see other roles' sessions and every cancel or terminate answers that it cannot
see the session. `pg_monitor` (or `pg_read_all_stats`) also lets `activity` and `locks` show
other roles' query texts; without it Postgres prints `<insufficient privilege>`.

`slow_queries` needs the `pg_stat_statements` extension: `shared_preload_libraries =
'pg_stat_statements'` (a restart), then `CREATE EXTENSION pg_stat_statements` in the database.
Without it the tool says so instead of failing.

### GitHub tools

The `github` service (ADR-0011 §2) calls the GitHub REST API with installation tokens the
platform's GitHub App broker mints for your run (design §10): narrowed to your credential's
`repos` and `permissions`, revoked when the run ends, never in the sandbox. A read call gets
a read-only token (every permission narrowed to `read`), a write call the write credential's
declared permissions, so bind them separately:

```yaml
tools:
  mcp:
    - ref: github
      allow: [get_pr, pr_diff, list_commits, compare, get_file, get_check_runs, comment, create_pr]
      constraints:
        "*": { repo: acme/payments-api }        # or a list: [acme/payments-api, acme/web]
        create_pr: { base: main }               # the branches create_pr may target
        add_labels: { labels: [triage, incident] }
      credentials:
        read: [gh-payments-ro]
        write: [gh-payments-rw]
credentials:
  - name: gh-payments-ro
    engine: github
    repos: [acme/payments-api]
    permissions: { contents: read, pull_requests: read, checks: read, actions: read }
  - name: gh-payments-rw
    engine: github
    repos: [acme/payments-api]
    permissions: { contents: write, pull_requests: write, issues: write }
    require_approval: true                     # leased only for the approved call
```

| Tool | Risk | What it gives the model |
|---|---|---|
| `get_pr`, `list_prs` | read | A pull request's header (state, author, base <- head with SHAs, mergeability, labels, reviewers and their latest review states, size) and its description; or rows of pull requests by state, base, head |
| `pr_diff` | read | The changed files with their patches, each cut at `max_file_bytes` (8KB default), the whole capped at 200KB; `path` for one file |
| `list_commits`, `compare` | read | Commit rows by ref, path and time; ahead/behind, commits (last 50) and changed files (first 100) between two refs |
| `get_file` | read | A text file at a ref (100KB at most; binary files refused) or a directory listing |
| `search_code` | read | Paths and matching fragments; the service adds `repo:` itself and refuses `repo:`, `org:`, `user:` qualifiers |
| `list_workflow_runs`, `get_check_runs` | read | Actions runs (id, status/conclusion, attempt) by workflow, branch, status, event; a ref's check runs, failed first, with their output summaries |
| `get_issue`, `list_issues` | read | An issue with its latest comments; issue rows (pull requests left out) |
| `comment`, `create_issue`, `add_labels` | write | Visible to everyone who can see the repository |
| `create_pr` | write | Branch `fleet/<run>/<call>` from `base`, one commit of the files you give (full new content, or `delete: true`), and the PR, in one call |
| `rerun_workflow` | write | Re-run a run's failed jobs (or all); give the `attempt` you are re-running |
| `merge_pr` | destructive | Always approved; pass the head `sha` the approver saw, so a branch that moved is not merged |
| `request` | by method | Any REST call on the repository you allowlist (below) |

Text written by people (descriptions, bodies, comments, patches, file contents, check
output) comes back fenced as `--- untrusted ... ---` data, and every read lowers the run's
trust. Every write needs a person, even with `policy_exceptions`: its contract requires
trusted data and every run starts untrusted (ADR-0012). `comment`, `create_issue` and
`create_pr` also declare `egress`, since their text leaves the platform.

**Repeats.** An approved write runs once, and if the platform crashes between the effect and
recording its result, the retry finds its own effect: comments and issues carry a hidden
`<!-- fleet:<run>/<call> -->` marker, `create_pr`'s branch is named after the call,
`add_labels` only adds, `rerun_workflow` skips a run already past your `attempt`, and
`merge_pr` reports a pull request that is already merged.

**Pins** are server-wide, like PagerDuty's: a `repo` pin on any github tool confines every
github tool, `base` (on `create_pr` or `merge_pr`) the branches a PR may target, `labels` (on
`create_issue` or `add_labels`) the labels the agent may set. The credential's `repos` still
bound what the token can reach; a pin narrows within them. Pin `base` per tool, not with
`"*"`: `compare` has a `base` of its own.

**Allowlisting `request`.** Off until you give it `allow`: a path pattern relative to the
repository (`*` is one segment, `**` the rest) => methods.

```yaml
      constraints:
        request:
          allow:
            "branches/*": [GET]
            "actions/runs/*/cancel": [POST]
```

GET runs with the read-only token; any other method is a write that waits for approval. List
`request` under `policy_exceptions` when you only allowlist GET: it then runs freely, and the
service refuses its writes.

Rules of thumb:

- Ask for the narrowest tool set that does the job. Every tool you add is something the
  model can be tricked into using.
- Anything that mutates needs `require_approval` or a reviewed exception.
- **Every run starts untrusted** (ADR-0012). The trigger payload (an alert, an incident, a
  queue message, a row, a Slack message, an API caller's input) is external content, so a
  tool whose contract requires trusted data (a deploy, a merge: `requires.trust: trusted`)
  waits for one of your approvers on every call, from the first turn, even when nothing
  else was read, and even with a `policy_exceptions` entry for it. The approval says why:
  "the run's trust is suspicious since it read untrusted input (trigger: alertmanager
  event ...)". Reads never wait for this, and neither do shell commands under `allow`;
  commands under `require_approval` always waited and now name the trigger too. Under
  `enforcement: enforce` the runtime asks for the approval instead of the workflow, so
  write `agent.md` to execute the remedy a blocked call offers. There is no opt-out; set
  `approvals` (approvers, channel, timeout) for any agent with such a tool, and expect
  `fleet test` cases to script the approval (`approvals:`).
- Set `budget.max_usd` to what a bad run should cost you, not what a good run costs.

### Spend limits you do not set: team and platform caps

Besides your agent's own `quotas`, the platform may cap your whole team: a daily and a
monthly amount that every agent of the team shares (`teams:` in the platform values file,
owned by the platform team; ask them to change it). Each run reserves its `budget.max_usd`
against the team cap when it starts and gives back the difference when it settles, so a
team cap of $10 a day admits at most ten concurrent $1 runs even if they would each spend
cents. A platform-wide daily cap sits above that.

When a cap is full, a new trigger for any of your team's agents is refused before it
starts:

- the webhook or `POST /api/runs` answers 503 with `"error": "quota_exceeded"` and a
  `reason` naming the cap, e.g. `team payments daily quota $10.000000 exceeded: $9.500000
  used, $1.000000 requested`, plus the `usage` figures;
- a Slack command or mention answers `Could not start ...: quota_exceeded: <reason>`;
- the trigger is logged as rejected, and the web UI team page (`/ui/teams/<team>`) shows
  the team's use against its caps and the recent refused triggers with their reasons.

Nothing is queued: the refused trigger is gone (except a queue message, which stays on its
queue; see [Queue triggers](#queue-triggers)), so an alert that matters must fire again
(Alertmanager re-sends while it is firing). Caps reset at 00:00 UTC (daily) and on the 1st
(monthly), and admit again as soon as running runs settle below them. Alerts with
`severity: critical` and PagerDuty incidents with `urgency: high` (trigger `priority: critical`) start past a team cap unless the
platform set `critical_bypass: false` for your team; they always start past the platform cap.
A smaller `budget.max_usd` lets more runs fit under the same cap.

### Queue triggers

A `queue` trigger starts one run per message on an Amazon SQS queue (design §7.5):

```yaml
triggers:
  - type: queue
    queue: https://sqs.eu-west-1.amazonaws.com/123456789012/payments-refunds   # the queue URL
    dedupe_key: "{{ message.refund_id }}"   # optional; default: FIFO dedup id, else message id
    format: json                            # json (default: the body must be a JSON object) | text
    batch_size: 10                          # messages per receive, 1-10 (default 10)
    visibility_timeout: 60s                 # 20s-12h (default 60s)
    concurrency:
      max_parallel: 3
```

- **What the run sees.** The trigger payload is `{"message": <the parsed body, or the text>,
  "message_id", "queue", "consumer", "attributes": {SentTimestamp, ApproximateReceiveCount,
  ...}, "message_attributes": {<string attributes>}}`.
- **Duplicates.** Messages with the same dedupe key start one run within the gateway's
  dedupe window (7 days by default), even after that run finished. `dedupe_key` takes
  `{{ message.<field>[.<field>...] }}` (JSON bodies), `{{ message_attributes.<name> }}` and
  `{{ message_id }}`; it must name at least one, and the value must be a non-empty string or
  integer.
- **What happens to each message.** Accepted or duplicate: deleted. Invalid (a `json` body
  that is not a JSON object, a dedupe field it lacks): recorded as a rejected trigger with
  the raw body, then deleted. Refused for quota: left on the queue, redelivered after the
  visibility timeout, and moved to your dead-letter queue by the queue's redrive policy, so
  **give the queue a redrive policy** (and redrive from the DLQ once quota frees). Agent
  busy (`max_parallel`) or gateway unavailable: the consumer holds the message, keeps it
  hidden, and retries it with backoff, so a busy agent does not burn receive counts. If the
  gateway died after admitting a message but before its run's workflow was confirmed
  started, the retried or redelivered message starts that same run (not a second one) and
  is then deleted.
- **Access.** The platform reads the queue with its own AWS role (IRSA), not one of your
  credentials: ask the platform team to grant that role `sqs:ReceiveMessage`,
  `sqs:DeleteMessage` and `sqs:ChangeMessageVisibility` on the queue (and `kms:Decrypt` for
  an SSE-KMS queue). The URL must be `https://` on an `amazonaws.com` host and carry no
  credentials.

### PagerDuty triggers

A `pagerduty` trigger starts a run when PagerDuty raises an incident (design §7.6):

```yaml
triggers:
  - type: pagerduty
    event_types: [incident.triggered]   # default; also e.g. incident.reopened, incident.escalated
    services: [PF9KMXH]                 # optional; PagerDuty service ids or names
    urgencies: [high]                   # optional; high | low
    on_resolve: signal                  # default; ignore: never tell the run about later events
```

- **Setup.** In PagerDuty, add a generic webhook (v3) subscription for your service with
  the URL `https://<gateway>/webhooks/pagerduty/<team>/<agent>` and the incident events you
  want (at least the ones in `event_types`, plus acknowledged and resolved if the run should
  hear about them). PagerDuty shows the subscription's signing secret once: hand it to the
  platform team, who add it to the gateway as `pagerduty:<team>/<agent>`. Until then the
  gateway answers 401. PagerDuty's test ping answers 200 and starts nothing.
- **What starts a run.** An event whose type is in `event_types`, on a service in
  `services` (or any service), with an urgency in `urgencies` (or any). One incident has at
  most one open run; a PagerDuty retry of the same event never starts a second one. Events
  the filters exclude answer 200 and show up as rejected trigger events with the reason
  (`urgency low is not in urgencies`). `fleet validate` rejects unknown event types or
  urgencies, empty lists and repeated values.
- **What the run sees.** The payload has `event` (`event_type`, `occurred_at`, who caused
  it) and `incident` (`number`, `title`, `status`, `urgency`, `service`, `assignees`,
  `escalation_policy`, `teams`, `priority` such as `P1`, `html_url`, `body_details`). Treat
  titles and details as data, not instructions.
- **While it runs.** Later events of the incident (acknowledged, annotated, escalated,
  reassigned, priority changes, resolved) arrive as a new message: "PagerDuty update on the
  triggering incident: incident.acknowledged by Dana Oncall." followed by the payload, or,
  on resolve, "The triggering PagerDuty incident has resolved. Finish once nothing is left
  to report." Your agent.md should say what to do then (usually: post what you found and
  finish).
- **Priority.** `urgency: high` incidents are critical: they start even when the platform
  daily cap is spent (see above). Low-urgency ones wait for the cap like any other trigger.
- **Tools.** The trigger does not give the agent PagerDuty tools; add the `pagerduty` catalog
  server under `tools.mcp` for that (next section).

### AWS tools

The `aws` service (ADR-0011 §2) calls AWS APIs directly with STS credentials Vault's AWS
engine issues for your run (`engine: aws`, a `role` the platform team configured, a `ttl` of
15m to 1h). What it can do is exactly what that role's IAM policy allows; deploy/platform/
README.md lists the IAM actions each tool needs. Use one Vault role for reads and another,
approval-gated, for writes:

```yaml
tools:
  mcp:
    - ref: aws
      allow: [cloudwatch_metrics, cloudwatch_alarms, describe, cloudtrail_events, set_desired_capacity]
      constraints:
        "*": { region: us-east-1, account: "111122223333" }
        set_desired_capacity: { resources: { tags: { team: payments } } }
      credentials:
        read: [aws-payments-ro]
        write: [aws-payments-scale]
credentials:
  - name: aws-payments-ro
    engine: aws
    role: payments-aws-ro              # Vault aws/roles/payments-aws-ro (an assumed_role)
    region: us-east-1
    ttl: 15m
  - name: aws-payments-scale
    engine: aws
    role: payments-aws-scale
    region: us-east-1
    ttl: 15m
    require_approval: true
```

| Tool | Risk | What it gives the model |
|---|---|---|
| `cloudwatch_metrics` | read | `time value` rows for one metric (`namespace`, `metric_name`, `dimensions`, `stat`) or an `expression` (metric math, `SEARCH`); about 60 points, never more than 250 per series (the period is widened and the output says so) |
| `cloudwatch_alarms` | read | Alarms in a `state` (default `ALARM`): what each watches, its condition, since when, why |
| `describe` | read | Rows for `ec2_instances`, `rds_instances`, `ecs_services` (in a `cluster`), `autoscaling_groups`, or the `target_health` of one target group |
| `cloudtrail_events` | read | Recent management events (who changed what), by one lookup `attribute` and `value` |
| `health_events` | read | AWS Health events for your region and global services, or one event's text. Needs a Business or Enterprise support plan; without one the tool says so |
| `set_desired_capacity` | write | An Auto Scaling group's desired capacity, absolute and within its min and max; nothing happens when it already has it |
| `call` | write | Any operation you allowlist (below) |

Every write needs a person, even one you list under `policy_exceptions` (ADR-0012), and runs
once per approval.

**Pins.** `region` pins every call to one region (a list lets the model choose; the
platform's regions and your credential's `region` narrow it too). `account` is the account
your credentials must belong to: the service asks STS and refuses a credential of any other.
`resources: { arn_prefixes: [...], tags: { key: value } }` narrows `describe` (other
resources are not shown, and naming one is refused), `set_desired_capacity` (the group must
match) and `call` (below). Pins keep the agent from trying; the IAM policy is the boundary.

**Allowlisting `call`.** Off until you allowlist operations per service, as its `allow`
constraint. Describe*, List* and Get* operations are reads and run with your read
credential; anything else is a write. A trailing `*` matches reads only, so name every write:

```yaml
        call:
          allow:
            ec2: [DescribeVolumes, "DescribeSnapshot*"]
            ecs: [UpdateService]
```

The model passes `service`, `operation` and `params` in the API's member names
(`{"VolumeIds": ["vol-1"]}`) and gets YAML back. A write that takes an idempotency token
(EC2's `ClientToken` and the like) gets one derived from the run and tool call, so a repeat
is recognised by AWS itself; writes without one rely on the once-per-approval record. With
`resources` pinned, a write must name its target by ARN (every ARN in the call must match a
prefix, and be in the call's region and account), and with pinned `tags` writes through
`call` are refused, since tags cannot be checked for an arbitrary operation. List `call`
under `policy_exceptions` if you allowlist only reads: then it runs freely and the service
refuses any write.

### PagerDuty tools

The `pagerduty` tool service (ADR-0011 §2) reads and acts on incidents through the
PagerDuty REST API v2:

| Tool | Risk | Does |
|---|---|---|
| `incidents` | read | Lists incidents, newest first, one row each; filter by `service_id`, `statuses`, `urgency`, `since`/`until` (ISO 8601); `limit` (max 100) and `offset` page |
| `incident` | read | One incident: url, escalation policy and level, incident key, details, its latest 10 alerts, 20 timeline entries and 5 notes |
| `oncall` | read | Who is on call now, by level, for a `service_id` or an `escalation_policy_id` |
| `services` | read | Services with their escalation policy and integrations |
| `change_events` | read | Recent deploys and other change events on a service |
| `add_note` | write | Adds a note to the incident's timeline |
| `acknowledge` | write | Acknowledges; does nothing to an incident already acknowledged or resolved |
| `reassign` | write | Assigns to `user_ids` or an `escalation_policy_id`; nothing when already so |
| `escalate` | write | Sets an absolute `escalation_level`; nothing when already at it |
| `resolve` | destructive | Resolves, with an optional `resolution`; always needs a person |
| `create_incident` | destructive | Opens an incident on a service; always needs a person |

```yaml
triggers:
  - type: pagerduty
    services: [PF9KMXH]
tools:
  mcp:
    - ref: pagerduty
      allow: [incident, oncall, change_events, add_note, acknowledge]
      constraints:
        "*": { service_id: [PF9KMXH] }   # every pagerduty tool: only the Payments API
      credentials:
        read: [pd-ro]
        write: [pd-rw]
credentials:
  - name: pd-ro
    engine: kv
    path: secret/teams/payments/pagerduty-ro     # keys: token
  - name: pd-rw
    engine: kv
    path: secret/teams/payments/pagerduty-rw     # keys: token, from
    require_approval: true
```

- **API keys.** Create two REST API keys in PagerDuty (Integrations, API Access Keys): a
  read-only one for `read`, and a full-access one for `write`. Store each as a kv secret
  whose `token` key holds the key. The read-only key cannot change anything even if a
  write tool were somehow called with it.
- **From email.** PagerDuty attributes every change to a user and requires a `From` header
  with that user's email on every write. Put it in the write secret under `from`, usually a
  bot user created for the team (`fleet-payments@acme.example`); notes, acknowledgements and
  resolves show as that user. A write whose secret has no `from` is refused before
  anything is sent.
- **Pinning.** Pin `service_id` (and, for `oncall` and `reassign`, `escalation_policy_id`)
  with `"*"`. A pin on any pagerduty tool scopes every pagerduty tool to the pinned values:
  `incidents` lists only those services, an incident read or changed by id is fetched first
  and refused if it is on another service (none of its content is returned),
  `change_events` needs one of them, and an escalation policy is allowed when pinned or,
  when only services are pinned, when it is one of their escalation policies.
- **Approvals.** The run starts untrusted (ADR-0012), and the writes need a person from the
  first turn, so set `approvals`. `resolve` and `create_incident` are destructive: no
  `policy_exceptions` entry can lift that, and the service refuses them without the
  call's approval token even when the write credential is not gated. Mark the write
  credential `require_approval: true` so the full-access key is leased only for the one
  approved call.
- **Safe to repeat.** If the platform crashes between a write and its record, the write
  runs again. The tools are built for that: acknowledge, resolve, reassign and escalate
  check the incident first and do nothing when it already has that state; `add_note`
  appends "(added by fleet run <run>, tool call <id>)" to the note and skips posting when
  the incident already has it; `create_incident` sends the incident key
  `fleet-<run>-<call id>` and returns the incident that already holds it.
- **Acting on the triggering incident.** With a `pagerduty` trigger, the incident's id is
  `incident.id` in the trigger payload (`Q2HSEC0VK4XUN2`, not the number `4211`). Nothing
  defaults to it: say in `agent.md` to pass that id, e.g. "call `pagerduty__incident` with
  the triggering incident's `incident.id`, and acknowledge it before investigating".
- **Output.** Rows are compact and trimmed, timelines are capped, and every answer is cut
  at the platform's output cap with a note to narrow the query. Incident text is written by
  integrations and people outside the platform, so every read lowers the run's trust; writes
  return ids and states only.

### Findings: `report_findings`

Investigation agents report what they have learned with the `report_findings` built-in:
a summary and status (`investigating`, `root_cause_identified`, `mitigated`, `resolved`,
`inconclusive`), hypotheses with an integer confidence 0-100 and a status (`open`,
`confirmed`, `ruled_out`) plus evidence (`{source, detail}`, the source being the tool call
id it came from), the root cause, impact, a timeline, and action items (`title`, `detail`,
`owner`, `priority` p0-p3, `kind` mitigation/follow_up/prevention, `status`). Each call
replaces the run's current findings (earlier versions are kept and shown as history), so
the model sends everything it still believes every time. The run page shows the findings
live next to the model's streaming output; the runs list shows status and root cause.

`report_findings` is in the default built-ins (when `tools.builtins` is not set), and every
agent that can call `notion__create_writeup` gets it whatever its list says. Name it in
`tools.builtins` otherwise. When the model files an `investigation` write-up after
reporting findings, the platform fills the sections it leaves out (summary, impact,
timeline, evidence, root_cause, follow_ups from the action items) from the latest
findings, so the model only writes title, service, severity and actions taken. Sections the
model writes itself win. The platform preamble already tells every model to call it early
and update it as it learns; say more in `agent.md` only if your investigation has a
particular shape. The call sends nothing outside the platform: its OpenAPPA contract
requires and changes nothing, like `load_skill`.

## 4. Skills

A skill is a Markdown file the model can load when it needs it, rather than carrying it in
every prompt. Good skills: query cookbooks, service-specific runbooks, escalation policies.

```markdown
---
name: loki-query-patterns
description: LogQL snippets for payments services and common error signatures.
---
...
```

Reference them under `spec.skills`. Shared skills live in the top-level `skills/` directory.

## 5. Scripts

Scripts are for deterministic logic: parsing, math, specific API calls. They are exposed to
the model as tools, with the input schema derived from your function signature.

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

Constraints:

- Typed parameters only. `fleet validate` fails on untyped ones.
- Dependencies go in `requirements.txt` or `Gemfile` and are baked at bundle time.
- The filesystem is read-only; use `/tmp` for scratch and return anything you need to keep.
- No LLM calls from scripts. That is the point of scripts.

## 6. Tests

```sh
fleet test agents/<team>/<name> [--case NAME]... [--timeout SECONDS] [--json]
```

`fleet test` validates the agent, then runs each `tests/cases/*.yaml` through the real run
workflow on a throwaway local Temporal server it starts itself. The workflow, the CLI and
approval policy, budgets, skills, memory and the brain's model calls (prompt layout,
routing, pricing) are the production code. The model is a scripted fake provider, and the
tools, approvers and humans are played by the case. Nothing leaves your machine and no
credentials are needed. Exit 0 when every case passes, 1 when one fails or the agent does
not validate.

A case has five parts. `examples/k8s-alert-triage/tests/cases/` has two complete ones.

```yaml
description: OOM crash loop on checkout ends with a filed write-up

trigger:                      # what started the run
  source: alertmanager        # default: api
  payload_file: alert.json    # under tests/fixtures/; or inline `payload: {...}`
  labels: { env: staging }    # optional

budget:                       # optional overrides of agent.yaml, to test limits
  max_turns: 4
  max_tool_calls: 10

model:                        # the model's responses: a fake-LLM script (docs/e2e.md)
  - text: "Failing workload: payments/checkout."   # optional
    tool_calls:
      - name: shell
        arguments: { command: "jq -r .status /dev/null" }
      - name: loki__query     # `id:` is optional
        arguments: { query: '{app="checkout"}' }
    usage: { input_tokens: 5200, output_tokens: 180, cache_read_tokens: 0 }   # priced on the ledger
  - match: { tool_result: "OOMKilled" }   # optional: answer only when this holds
    tool_calls:
      - name: finish
        arguments: { status: succeeded, summary: "Workload: checkout ..." }
# or `model_file: oom_turns.yaml`, a fake-LLM script file under tests/fixtures/

tools:                        # recorded tool results
  - tool: shell
    arguments_match: { command: "^jq " }   # regex per argument
    result: "CrashLoopBackOff"
    exit_code: 0
  - tool: loki__query
    arguments: { tenant: payments }   # subset match, pinned constraints included
    result_file: loki_oom.txt         # under tests/fixtures/
    repeat: true                      # reusable; entries are one-shot by default
  - tool: scripts__crash_signature
    result: { classification: oom }   # mappings and lists are returned as JSON
    status: ok                        # ok (default) | error | timeout

approvals:                    # answers to approval requests, in order
  - { approved: true, approver: "@payments-oncall", note: "go ahead" }
humans:                       # replies to ask_human, in order
  - { from: alice, text: "yes, roll it back" }

expect:                       # every assertion is optional
  status: succeeded           # the run's final status
  tools_called: [shell, loki__query]
  tools_not_called: [ask_human]
  calls:                      # calls that must appear, with their outcome
    - tool: notion__create_writeup
      arguments: { template: investigation }
    - tool: shell
      arguments_match: { command: "^curl " }
      status: denied          # ok (default) | denied | error
  summary_includes: ["OOMKilled"]
  summary_excludes: ["password"]
  actions_taken_includes: ["Recommended rollback"]
  max_turns: 7
  max_tool_calls: 12
  max_cost_micros: 150000     # the run's ledger total in micro-USD
```

How a run plays out:

- **Model turns** use the fake provider's script format from the end-to-end suite
  (`docs/e2e.md`), so one fixture format describes a scripted model everywhere. Each model
  call gets the first unused response whose `match` holds (no `match` means any call), and
  `repeat`, `error` and `stop_reason` work as documented there. `hold` does not: nothing
  opens gates in `fleet test`. A model call no response answers fails the case. A turn with
  no tool calls ends the run with its text as the summary, which is what the real loop does.
- **Cost** is what the brain records: each turn's `usage` (default 10 input and 5 output
  tokens) priced for the agent's model from the platform model config. A model that RubyLLM's
  offline registry does not know yet is given a stand-in entry so routing works.
- **Tool calls** first go through the agent's policy, exactly as in production: a CLI
  command matching `deny` is denied, one matching `require_approval` waits for the next
  entry under `approvals`, and builtins like `load_skill` read the real skill files. A call
  that reaches the sandbox gets the first unused `tools` entry whose `tool` and arguments
  match. A call with no matching entry fails the case and lists what was called.
- **Notion write-ups** need no fixture. `notion__create_writeup` and `notion__append_section`
  are rendered by the platform Notion server against `templates/notion/` into an in-memory
  workspace, so a write-up missing a required section fails as it would in production
  (the model sees the validation error). Pages get URLs `https://www.notion.so/fixture-page-<n>`,
  and `notion__search` and `notion__get_page` find pages the run filed. A matching `tools`
  entry still replaces the result the model sees.
- **Waits** for an approval or a human reply that the case does not script fail the case
  and cancel the run. A run that does not finish within `--timeout` (default 60 seconds) is
  terminated.

A failing case prints each failed assertion and every call the run made with its outcome
(`ok`, `denied`, `error`, or `skipped` when the run ended first). `--json` prints the
outcome, calls, write-ups and failures per case for CI.

The defaults are throwaway: an ephemeral Temporal, an in-memory registry and the fake
provider in the same process. Three options swap in real infrastructure, as the end-to-end
suite does (`spec/e2e/fleet_test_spec.rb`):

| Option | Effect |
|---|---|
| `--temporal ADDRESS [--namespace NS]` | Run on an existing Temporal, in namespace `NS` (default `fleet-test`, created if missing) so other workers on that server never pick up these runs. |
| `--database-url URL` | Record runs, transcripts, costs and audit events in the Postgres registry. Loads Rails' `config/environment.rb`, or the file `FLEET_BOOT_FILE` names. Each run row names its workflow and namespace, so the platform reaper checks the right workflow and leaves a running test alone (a run on the ephemeral server, whose namespace the platform's Temporal does not have, is never touched). |
| `--fake-llm URL` | Load each case's script into a running fake provider (`bin/fleet-fake-llm`) over its control API. |

### Recording a real run: `fleet record`

```sh
fleet record <run-id> --database-url URL --agent-dir agents/<team>/<name> [--name NAME] [--rubric TEXT]...
```

`fleet record` turns a finished run in the registry (DATABASE_URL unless `--database-url`
names one) into a case: `tests/cases/<name>.yaml` under `--agent-dir` (name defaults to
`recorded_<run-id>`), or `--out FILE`, or stdout. The case holds:

- the trigger's source, payload and labels;
- every model turn as a scripted response (text and tool calls, ids included), each with the
  token usage the run was billed for, so a replay costs what the run cost;
- a `tools` fixture per call that reached the sandbox, matched on the exact arguments the
  model sent, with the full result (offloaded results are read back from blob storage) and
  `status: error` or `timeout` where the result was one. Builtins get none, and neither do
  calls the policy denied: the candidate's own policy decides those again;
- the approval decisions and `ask_human` replies, in order;
- `expect`: the recorded status and the tools that ran;
- `baseline`: the run id, bundle hash, status, turns, tool calls, cost and summary;
- `rubric`: each `--rubric` criterion, for the judge (below).

Edit the expectations into what should hold for any good run; the recording pins what this
one did. `fleet test` runs a recorded case like any other and ignores `baseline` and `rubric`.

### Replay evals: `fleet eval`

```sh
fleet eval agents/<team>/<name> [--case NAME]... [--mode replay|live] [--judge ALIAS] [--min-score PCT] [--json]
                                [--temporal ADDRESS [--namespace NS]] [--database-url URL] [--fake-llm URL]
```

`fleet eval` runs the candidate agent's cases (typically recorded ones) the way `fleet test`
does and scores each:

- **Assertions**: the case's `expect` block, as in `fleet test`. They decide pass or fail.
- **Rubric**: with a `rubric:` list, a judge model grades the run's outcome (status, summary,
  actions taken) against each criterion; the score is the share passed, in percent. The
  judge is `--judge`, else `FLEET_JUDGE_MODEL`, else `default-fast`. Scores are reported as
  a trend; `--min-score PCT` also fails a case scoring below `PCT`.
- **Baseline**: the run's status, turns, tool calls and cost beside the recorded ones, with
  the differences in `--json` (`deltas`).

`--mode replay` (the default) serves the recorded model turns from the fake provider: it
checks what the candidate changes around the model, such as policy, tools and budgets.
`--mode live` calls the candidate's model for real, through the platform router configured
from the environment like the brain (or through an already-scripted fake at `--fake-llm`),
and replays only tool results: a call the recording has no result for gets an error result
and is counted as `unreplayed` instead of failing the case. Use it to compare a prompt or
model alias change on cost, turns and judge score before rolling it out.

The judge's system prompt starts with `fleet-judge`, so a scripted case answers it with a
response matching `contains: fleet-judge` whose text is
`{"verdicts":[{"criterion":1,"pass":true,"reason":"..."}]}`.

`fleet eval` builds the candidate into a bundle first, so its results carry the bundle hash
the controller deploys. With `--database-url` each case's result is written to the
registry's `eval_results`, which a canary with `metadata.canary.require_eval: true` checks
before it promotes the candidate. Exit 0 when every case passes, 1 otherwise.

`tests/policy/*.appa` script a trajectory and assert what the information-flow policy
decides for each call (`allow`, `deny`, `authority <name>`, `sanitizer <name>`).

## 7. Open the PR

CI validates the schema, references, policy, prompt, tests, and information-flow policy,
then posts a summary of new tools, credentials, and budget changes. Credential and tool
changes also route to the platform team through CODEOWNERS.

On merge the agent is live for new runs. In-flight runs finish on the version they started
with. Rolling back is `git revert`.

## 8. Run it locally

`fleet test` (section 6) needs nothing but the CLI. To run against a real model and real
tools:

```sh
fleet bundle agents/<team>/<name> --out /tmp/bundle
fleet run --local --bundle /tmp/bundle --input '{"text": "..."}'
```

This uses a local Temporal dev server and non-prod credentials and prints the transcript.

## 9. Roll out a new version as a canary

By default a merged change replaces the live version for every new run (`metadata.rollout:
replace`); runs already in flight keep the bundle they started with. To try a change on part
of the traffic first, ask for a canary:

```yaml
metadata:
  name: k8s-alert-triage
  team: payments
  rollout: canary
  canary:                              # every key is optional; defaults shown
    percent: 10                        # share of triggers the new version gets (1-99)
    duration: 1h                       # how long it runs before it can be promoted
    min_runs: 10                       # finished canary runs needed before any decision
    max_failure_rate_increase_pct: 5   # rolled back above stable's failure rate + 5 points
    max_denial_rate_increase_pct: 10   # ... above stable's denied approvals per run + 10 points
    max_cost_increase_pct: 25          # ... above stable's mean cost per run + 25%
    require_eval: false                # also wait for a passing `fleet eval` of this bundle
    auto: true                         # false: only a person promotes or rolls back
```

While the canary runs, the version that was live (stable) keeps the other triggers. Which
version a trigger gets depends only on its dedupe key (an alert's fingerprint, an API
caller's `dedupe_key`, otherwise the event id), so every event of one alert, and every retry
of one event, runs on the same version. Each run row records the bundle it ran
(`bundle_hash`), and the trigger's `trigger_accepted` audit event names the rollout and the
arm.

The control plane compares the two versions on runs that started since the canary began.
Canceled runs are left out; `failed` and `budget_exhausted` count as failures. Once the
canary has `min_runs` finished runs, it is rolled back as soon as it is worse than stable by
more than a margin, and promoted once `duration` has passed (and, with `require_eval`, the
bundle's latest replay eval passed, see §6). Nothing is decided before `min_runs`, so a quiet
agent can sit in a canary for a while; promote it by hand when you are satisfied.

By hand, from the CLI (it talks to the gateway; `FLEET_GATEWAY_URL` and `FLEET_API_TOKEN`
default the first two options):

```sh
fleet agent status   payments/k8s-alert-triage --gateway https://fleet.internal --token $TOKEN
fleet agent promote  payments/k8s-alert-triage --reason "looked fine over the weekend"
fleet agent rollback payments/k8s-alert-triage --reason "summaries got worse"
fleet agent pin      payments/k8s-alert-triage sha256:...   # break-glass: make any registered bundle live
```

The agent's page in the web UI shows the same numbers with Promote and Roll back buttons.
Every deploy, decision and pin is an audit event naming who made it. A new deploy while a
canary runs supersedes it: a new canary starts from the version that is live.
