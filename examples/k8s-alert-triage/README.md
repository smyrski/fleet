# k8s-alert-triage

The example agent: it triages Alertmanager alerts for the payments namespace, reads cluster
state through the `kubernetes` tool service, logs through the `loki` tool service and
metrics and alerts through the `prometheus` tool service, classifies crashes with a script,
rolls back a bad deploy once a person approves, and files its write-up through the `notion`
tool service. `bin/fleet validate examples/k8s-alert-triage` checks it and
`bin/fleet test examples/k8s-alert-triage` runs its cases (`tests/cases/`).

Kubernetes, Loki, Prometheus and Notion are platform tool services (ADR-0011): mounted in the
control plane, they lease their credentials themselves with the run's tool token, so no
cluster, Loki or Notion token enters the sandbox. The shell runs `jq` and `grep` only and gets no
credentials.

## The kubernetes tool service

The agent allows six of the service's tools (ADR-0011 §2, `lib/fleet/controller/catalog/kubernetes.yaml`):
`get`, `describe`, `events`, `pod_status` and `rollout_status` to read pods, events and
rollouts, and `rollout_undo` as its only cluster change. Every call is pinned to the
`payments` namespace (`constraints: { "*": { namespace: payments } }`), so the model never
names it and the server refuses any other.

- The read tools run with `k8s-payments-ro` (Vault role `payments-readonly`, scoped to
  `payments`).
- `rollout_undo` is a write: each call waits for `@payments-oncall`'s approval (the YAML
  default for writes, and its contract needs trusted data, which a run started by an alert
  never has, ADR-0012). Only an approved call runs, with `k8s-payments-rollback`
  (`require_approval: true`), which is leased for that call and nothing else.

`tests/cases/crashloop_oom.yaml` lists the pods and warnings with `kubernetes__get` and
`kubernetes__events` and confirms the OOM with `kubernetes__describe`;
`tests/cases/deploy_regression_rollback.yaml` checks the revisions with
`kubernetes__rollout_status` and rolls back with an approved `kubernetes__rollout_undo`.
`tests/policy/basic.appa` replays the same flow: cluster reads are allowed, and the
rollback asks `fleet-approval`.
