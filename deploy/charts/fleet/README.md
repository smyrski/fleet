# Fleet platform chart

Deploys the Fleet platform (design §18) from the one platform image
`ghcr.io/fleet/platform`:

| Component | Kind | Role (`args`, replacing the image's CMD under `tini --`) | Probe |
|---|---|---|---|
| `web` | Deployment + Service (+ optional Ingress) | `bin/rails server -b 0.0.0.0 -p 3000`: gateway, UI, API, `/mcp/<name>`, Slack, authority, GitHub broker | `GET /healthz` on `http` (3000) |
| `brain` | Deployment | `bin/fleet-brain` (task queue `brain`) | `GET /healthz` on `health` (`FLEET_HEALTH_PORT`, 8081) |
| `control` | Deployment | `bin/fleet-control` (task queue `control`, sandboxes, Vault, reaper, pollers, SIEM and chargeback exporters) | `GET /healthz` on `health` (8081) |
| `migrations` | pre-install/pre-upgrade hook Job | `bin/rails db:migrate` | none |

Temporal is not part of this chart (deploy/temporal). Postgres and Vault are external.

The workers open their health port only once Temporal and the registry are connected, so one
endpoint serves as startup, readiness and liveness probe. Every probe is a value
(`components.<name>.{startup,liveness,readiness}Probe`); `null` removes one, and replacing the
handler needs the old one nulled (`livenessProbe: {httpGet: null, exec: {...}}`), because Helm
merges maps.

## Install

```sh
kubectl create namespace fleet
kubectl -n fleet create secret generic fleet-platform \
  --from-literal=DATABASE_URL=postgres://... --from-literal=SECRET_KEY_BASE="$(openssl rand -hex 64)" ...
helm upgrade --install fleet deploy/charts/fleet --namespace fleet \
  -f deploy/platform/values.yaml -f fleet-prod.yaml
```

The first file is the platform facts (or this cluster's copy of deploy/platform/values.yaml),
the second the chart settings for the environment.

The release namespace must be `serviceAccounts.namespace` (`fleet`); rendering fails
otherwise, because the IRSA trust policies name `system:serviceaccount:fleet:<account>`.
`sandbox.namespace` must differ from it (rendering fails, as `fleet-control` would).

`ci/production-values.yaml` is a complete production example.

## Platform values: deploy/platform/values.yaml is a values file of this chart

The per-cluster facts (`sandbox`, `serviceAccounts`, `control`, `teams`, `teams_default`) are
top-level keys of the chart's values, with the same names and shape as
`deploy/platform/values.yaml`, so that file (or a per-cluster copy) is passed with `-f` and
stays the single source of truth. The chart:

- renders those keys into the ConfigMap `<release>-platform`, mounted read-only at
  `/etc/fleet/platform/values.yaml` in `web` and `control`, with `FLEET_PLATFORM_VALUES`
  pointing at it (the image's own baked-in default is not used);
- names and annotates the service accounts from `serviceAccounts` (IRSA below);
- puts the Role, RoleBinding, namespace and default-deny NetworkPolicy in
  `sandbox.namespace`;
- rolls `web` and `control` when the file changes (pod annotation `checksum/platform`). The
  gateway reads team caps only at boot.

The chart's `values.yaml` carries a copy of the file's defaults; a spec fails when the two
drift apart. Reading the file with `.Files.Get` was rejected because Helm cannot read outside
the chart directory, and `--set-file` would hide the facts the chart itself needs (namespace,
accounts) inside a string.

Note on `control`: the top-level `control` key is the platform file's (sandbox mode, reaper
grace). The control Deployment's settings are `components.control`.

## What an operator must set

| Value | Why |
|---|---|
| A Secret `fleet-platform` (or `secrets.existingSecret`) with `DATABASE_URL` and `SECRET_KEY_BASE` | Required by every role; pods do not start without them |
| `image.digest` | Pin the platform image (`sha256:...`); without it the tag is `appVersion` |
| `temporal.address`, `temporal.namespace` | The Temporal frontend and this environment's namespace (`fleet-prod`, ...) |
| `sandbox.platformEgress` | Sandboxes reach nothing else: list the Temporal frontend, Vault, the gateway (`<release>-web.<ns>.svc.cluster.local:80`) and the OTel collector |
| `sandbox.runtimeClasses.strong.runtimeClassName` | From `fleet doctor`; null refuses `isolation: strong` agents |
| `serviceAccounts.brain.annotations` (`eks.amazonaws.com/role-arn`) | Bedrock through IRSA; `serviceAccounts.control` too with queue triggers |
| `env.web.VAULT_ADDR`, `env.control.VAULT_ADDR` and the `VAULT_TOKEN` secret key | Run tokens, tool tokens (ADR-0011: control issues them, the web role's `/mcp` mounts read them) and the GitHub broker; without them runs get no credentials. Set `env.control.FLEET_PLATFORM_MCP_URL` to the web Service's `/mcp` when it is not the catalog default |
| `otel.endpoint`, `env.control.FLEET_SIEM_URL`, `env.control.FLEET_CHARGEBACK_URL` | Optional exporters, with `FLEET_SIEM_TOKEN` / `FLEET_CHARGEBACK_TOKEN` keys in the Secret |
| `components.web.ingress` | Optional external access (webhooks, Slack, UI) |

## Environment

`env.shared`, `env.web`, `env.brain` and `env.control` map every non-secret variable in
deploy/platform/README.md to a value (`null` leaves it unset; values are strings). Each
component gets one ConfigMap `<release>-<component>-env` (via `envFrom`), merged from what
the chart sets, then `env.shared`, then the component's own map. The chart sets:

| Variable | From | Components |
|---|---|---|
| `RAILS_ENV` | `railsEnv` (`production`) | all |
| `TEMPORAL_ADDRESS`, `TEMPORAL_NAMESPACE` | `temporal.*` | web, brain, control |
| `TEMPORAL_TLS_CERT`, `TEMPORAL_TLS_KEY`, `TEMPORAL_TLS_CA`, `TEMPORAL_TLS_SERVER_NAME` | `temporal.tls.*` (when enabled) | web, brain, control |
| `OTEL_EXPORTER_OTLP_ENDPOINT` | `otel.endpoint` (when set) | web, brain, control |
| `FLEET_PLATFORM_VALUES` | the mounted platform file | web, control |
| `PORT` | `components.web.port` | web |
| `FLEET_BOOT_FILE` | `<appRoot>/config/environment.rb` (`/app`) | brain, control |
| `FLEET_HEALTH_PORT` | `components.<worker>.healthPort` (8081) | brain, control |
| `FLEET_GATEWAY_URL` | `gatewayUrl`, else the web Service's in-cluster URL | control |
| `KUBECACHEDIR` | `/tmp/kube-cache` (the root filesystem is read-only) | control |
| `FLEET_MODEL_REGISTRY_PATH` | `/tmp/models.json` (written at boot) | brain |

A component's `env` map may override any of these. `components.<name>.extraEnv` takes raw
EnvVar entries (`valueFrom` included).

## Secrets

The chart creates no Secret and never takes a secret as a value. `secrets.env` maps each
secret variable to a key of an existing Secret and the components that receive it:

| Variable | Components | Required |
|---|---|---|
| `DATABASE_URL`, `SECRET_KEY_BASE` | web, brain, control, migrations | yes |
| `VAULT_TOKEN`, `SLACK_BOT_TOKEN` | web, control | no |
| `ANTHROPIC_API_KEY`, `OPENAI_API_KEY` | brain | no |
| `SLACK_SIGNING_SECRET`, `FLEET_WEBHOOK_SECRETS`, `FLEET_UI_PASSWORD`, `FLEET_UI_PROXY_SECRET` | web | no |
| `FLEET_DATABASE_TRIGGER_SECRET`, `FLEET_QUEUE_TRIGGER_SECRET`, `FLEET_APPA_AUTHORITY_SECRET`, `FLEET_SIEM_TOKEN`, `FLEET_CHARGEBACK_TOKEN` | control | no |

Each entry may set `secretName` (default `secrets.existingSecret`, `fleet-platform`), `key`
(default the variable's name) and `optional` (default true: a missing key leaves the
variable unset and the feature off). Rendering fails when a secret variable appears in an
`env` map or `migrations.env`. More entries (static AWS keys, say) can be added in the same
shape.

`FLEET_GITHUB_APP_KEY` is not a secret: it is the Vault KV path of the GitHub App's private
key, which the broker reads with its Vault token.

Populating the Secrets is outside the chart. External Secrets Operator or the Vault Secrets
Operator can sync them (an `ExternalSecret` or `VaultStaticSecret` targeting
`fleet-platform`); integrating either into the chart is out of scope. Control's
`VAULT_TOKEN` is a static (periodic) token read from the Secret: the processes read
`VAULT_TOKEN` from the environment only, so Vault Kubernetes auth for control itself would
need a sidecar or code that does not exist yet. Its policy is in deploy/platform/README.md.

## Service accounts and IRSA

One ServiceAccount per process from `serviceAccounts`: `fleet-gateway` (web), `fleet-brain`,
`fleet-control`, each with its `annotations`. `eks.amazonaws.com/role-arn` on `brain` gives it
Bedrock, on `control` SQS for queue triggers (deploy/platform/README.md, "AWS identity").
`automountServiceAccountToken` is false for web and brain (they never call the Kubernetes
API; the IRSA token is a separate projected volume) and true for control only. The migration
Job runs as a hook ServiceAccount `<release>-migrations` without a token.

## RBAC

Control is the only component with Kubernetes access: a Role in `sandbox.namespace` and a
RoleBinding to `fleet-control`, nothing cluster-wide and nothing in its own namespace. The
verbs are exactly what `Fleet::Control::Sandbox::Kubectl` runs for `KubernetesBackend`:

| kubectl call | Used for | Verbs |
|---|---|---|
| `apply -f -` (client-side) | `sandbox.start`: ServiceAccount, NetworkPolicy, Secret, Pod | get, create, patch |
| `wait --for=condition=Ready pod/<p>` | waiting for the pod | get, list, watch (pods) |
| `get pod <p> -o jsonpath` | the pod's phase | get (pods) |
| `get pods,secrets,networkpolicies,serviceaccounts -l ...` | the reaper's sweep | list |
| `delete <kind> <name> --ignore-not-found --wait=false` | `sandbox.stop`, reaper | get, delete |

Resources: `pods`, `secrets`, `serviceaccounts` (core) and `networkpolicies`
(`networking.k8s.io`). No `update`, `deletecollection`, `pods/log`, `pods/exec` or
`pods/attach`. A spec maps every public `Kubectl` method to its verbs and fails when the
Role differs, so a new kubectl call needs this table and `templates/rbac.yaml` updated.

## Sandbox namespace

With `sandboxNamespace.create` (default) the chart creates `sandbox.namespace` labelled
`pod-security.kubernetes.io/enforce: restricted` (sandbox pods meet it) and annotated
`helm.sh/resource-policy: keep`, so uninstalling does not delete running sandboxes. With
`sandboxNamespace.defaultDenyNetworkPolicy` it adds a NetworkPolicy selecting every pod with
no ingress or egress rule; each run's own policy (created by control) adds DNS, the agent's
`sandbox.egress` and `sandbox.platformEgress` for that pod. Policies need a CNI that enforces
them.

## Security

Every pod: `runAsNonRoot`, uid/gid 1000, seccomp `RuntimeDefault`, `enableServiceLinks:
false`; every container: `readOnlyRootFilesystem`, `allowPrivilegeEscalation: false`, all
capabilities dropped. The schema refuses values that relax these. The only writable path is
an emptyDir at `/tmp` (memory-backed): `components.<name>.tmpSizeLimit`, 256Mi for web and
brain, 512Mi for control (raise it with `control.sandboxMode: local`, where sandboxes run
under `/tmp`), `migrations.tmpSizeLimit` 256Mi.

Every component has a PodDisruptionBudget (`maxUnavailable: 1`) and spreads over zones and
nodes (`topologySpread`, ScheduleAnyway; a component's own `topologySpreadConstraints` wins).

## Temporal mTLS

`temporal.tls.enabled` mounts `temporal.tls.secretName` (cert-manager's `fleet-worker-client`,
keys `tls.crt`, `tls.key`, `ca.crt`) read-only at `/etc/fleet/temporal-tls` in web, brain and
control and sets `TEMPORAL_TLS_CERT`, `TEMPORAL_TLS_KEY`, `TEMPORAL_TLS_CA` (paths, the
Temporal CLI's names) and `TEMPORAL_TLS_SERVER_NAME`. **The Fleet processes do not read these
yet**: `Temporalio::Client.connect` is called without TLS options in the gateway, brain and
control. Until that lands, enabling it only mounts the files.

## Migrations

`bin/rails db:migrate` runs as a pre-install/pre-upgrade hook (weight 0, after its hook
ServiceAccount at -10), with `RAILS_ENV`, `migrations.env` and the secrets listed for
`migrations` inline, because hooks run before the release's ConfigMaps exist. A failed
migration fails the install or upgrade and leaves the running pods alone. The Job is deleted
when it succeeds and kept for `ttlSecondsAfterFinished` when it fails.

## Testing

```sh
helm lint --strict deploy/charts/fleet -n fleet -f deploy/platform/values.yaml
helm lint --strict deploy/charts/fleet -n fleet -f deploy/platform/values.yaml -f deploy/charts/fleet/ci/production-values.yaml
helm template fleet deploy/charts/fleet -n fleet -f deploy/platform/values.yaml \
  -f deploy/charts/fleet/ci/production-values.yaml | kubeconform -strict -summary -kubernetes-version 1.29.0
bundle exec rspec spec/deploy        # part of `bundle exec rake`; skipped when helm is missing
```

`spec/deploy/fleet_chart_spec.rb` renders the chart with `helm template` and checks the
security contexts, the Role against the kubectl calls, secret references (no Secret, no
secret in a ConfigMap, plain secret values refused), that every variable in
deploy/platform/README.md is either a secret reference, set by the chart, injected by EKS, or
listed under the component that reads it and rendered into its ConfigMap, the platform
values file and its drift from deploy/platform/values.yaml, Temporal TLS, probes and the
migration hook.
