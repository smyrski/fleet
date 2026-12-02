# Fleet platform deployment

One Ruby application, four deployable units that differ only by entrypoint under `bin/`
(design §18). `values.yaml` in this directory carries the per-cluster facts that the design
keeps out of code (RuntimeClass mapping, sidecar image, sandbox namespace, platform service
accounts). Everything
else is environment.

On Kubernetes the Helm chart `deploy/charts/fleet` deploys the platform (web, brain and
control Deployments, the migration hook Job, service accounts, control's Role in the sandbox
namespace) and sets this environment: `values.yaml` here is one of the chart's values files,
every non-secret variable below is a key under the chart's `env.<component>`, and every
secret is a reference to a key of an existing Secret (`secrets.env`). See
`deploy/charts/fleet/README.md` for what an operator must set. The API, Alertmanager, GitHub
and other webhook source secrets are all entries of `FLEET_WEBHOOK_SECRETS`.

## Platform image

Every platform process runs from one image, `ghcr.io/fleet/platform:<tag>`, built from
`deploy/images/platform/Containerfile`. The command selects the role. The sandbox has its
own image (`sandbox/images/base/Containerfile`, design §9.1).

```sh
bundle exec rake image:build                     # podman; tags ghcr.io/fleet/platform:<12-char commit>[-dirty]
VERSION=1.4.0 bundle exec rake image:build       # tags ghcr.io/fleet/platform:1.4.0
IMAGE=localhost/fleet/platform:dev bundle exec rake image:build
```

The tag is `VERSION` when set and the short commit otherwise. The OCI labels carry the
version, the full commit (`org.opencontainers.image.revision`) and the build time. The image
is built for the host's architecture (amd64 and arm64 are supported); for a multi-arch
manifest, use `podman build --platform linux/amd64,linux/arm64 --manifest ...` with the same
Containerfile.

### Roles

| Role | Command | Port | Liveness and readiness probe |
|---|---|---|---|
| control plane: gateway, `/api`, web UI (`/ui`), Slack, `/appa/authority`, `/credentials/github`, `/mcp/<name>` | `bin/rails server -b 0.0.0.0 -p 3000` (the image's default `CMD`) | 3000 | `httpGet /healthz` on 3000 |
| brain worker (task queue `brain`) | `bin/fleet-brain` | 8081 (health only) | `httpGet /healthz` on 8081 |
| control worker (task queue `control`) | `bin/fleet-control` | 8081 (health only) | `httpGet /healthz` on 8081 |
| migrations (a Job, or a pre-install/pre-upgrade hook, run before the roles roll) | `bin/rails db:migrate` | none | the Job's exit code |

The entrypoint is `tini --`, so a command replaces only `CMD` (Kubernetes `args`, or
`command` without the entrypoint; both work). tini is PID 1. It forwards `TERM` and reaps
zombies, including local sandboxes that exit after their parent stops. On `TERM` the workers
stop polling and shut down. Temporal retries an interrupted activity on another replica, and
workflows resume from history.

**Health checks.**

- The control plane's `GET /healthz` answers `200 {"status":"ok"}` once Rails has booted.
  It does not touch Postgres or Temporal, so a database outage does not restart every
  replica. Production Rails sets `assume_ssl`, so a plain-HTTP probe is served without the
  HTTPS redirect, and `/healthz` is left out of the request log.
- Each worker answers `GET /healthz` on `FLEET_HEALTH_PORT` with
  `200 {"status":"ok","worker":"fleet-brain"}` (or `fleet-control`), using
  `Fleet::WorkerHealth`. The port opens only after the worker has connected to Temporal and
  the registry and is about to poll, and it closes when the worker shuts down. So one probe
  serves as startup, readiness and liveness. A worker that fails to boot exits, and the pod
  restarts. `FLEET_HEALTH_BIND` changes the bind address (default `0.0.0.0`). Unset
  `FLEET_HEALTH_PORT` turns the endpoint off.

### Runtime contract

- **User**: uid and gid 1000 (`fleet`). Set `runAsNonRoot: true` and `runAsUser: 1000`.
  Nothing in the image is writable to that user.
- **Filesystem**: the image works with `readOnlyRootFilesystem: true`, and Fleet expects
  it. `/tmp` must be writable: use an `emptyDir` (`medium: Memory` is fine), with a
  `sizeLimit` of 256Mi for the server and the brain. Control in kubernetes mode needs the
  same; local sandbox mode needs more. Rails' `tmp/` is a symlink to `/tmp`, so its cache
  and the empty `pids`/`sockets` directories land there. The server writes no pid file.
  Logs go to stdout.
- **Security context**: `allowPrivilegeEscalation: false`, `capabilities: {drop: [ALL]}`.
  The image needs no capability.
- **Secrets**: none are baked in. There is no `config/master.key` or credentials file:
  `SECRET_KEY_BASE` comes from the environment, and so do `DATABASE_URL`, provider keys,
  Vault tokens and webhook secrets (the tables below).

The image sets these defaults:

| Variable | Value | Why |
|---|---|---|
| `RAILS_ENV` | `production` | `config/environments/production.rb`; Postgres from `DATABASE_URL` |
| `FLEET_BOOT_FILE` | `/app/config/environment.rb` | the workers boot Rails, so `DATABASE_URL` selects the Postgres registry |
| `FLEET_HEALTH_PORT` | `8081` | the workers' health endpoint (the server ignores it) |
| `FLEET_SANDBOX_ROOT` | `/tmp/fleet-sandboxes` | local sandbox mode's run directories, on the tmpfs |
| `FLEET_MODEL_REGISTRY_PATH` | `/tmp/fleet/models.json` | the brain's persisted model registry snapshot |
| `HOME`, `TMPDIR`, `XDG_CACHE_HOME` | `/tmp`, `/tmp`, `/tmp/.cache` | CLI caches (kubectl's discovery cache) on the tmpfs |
| `BUNDLE_WITHOUT` | `development:test` | only the production bundle is installed |

Every role and the migrate Job need `DATABASE_URL` and `SECRET_KEY_BASE`. All of them boot
Rails in production, which refuses to start without a secret key base, and there is no
credentials file to fall back on. Use the same Secret for all of them. The workers need
`TEMPORAL_ADDRESS` and `TEMPORAL_NAMESPACE`, and so does the server, which starts runs.
`FLEET_PLATFORM_VALUES` defaults to the copy of `deploy/platform/values.yaml` baked into
the image. A chart mounts its own values file (a ConfigMap) and points this variable at it.

**What else is in the image.**

- `kubectl` v1.37.2, verified against a pinned sha256 per architecture. `fleet-control`
  shells out to it in kubernetes sandbox mode (`KUBECTL`, using the in-cluster service
  account).
- `ps` (procps). Local sandbox mode uses it to check a sandbox's parent.
- The production gems, with assets precompiled into `public/assets` (Propshaft).

The roles shell out to nothing else. Vault is reached over HTTP through the `vault` gem, and
the OpenAPPA `appa` CLI is used only by `fleet validate` in CI, so neither binary is in the
image. Bootsnap is not used by the application, and the importmap UI needs no Node, so
neither is in the image. Local sandbox mode inside the image runs an agent's Ruby scripts
only, because the image has no `python3`. Production sandboxes run in kubernetes mode from
the sandbox image.

`spec/e2e/platform_image_spec.rb` (`FLEET_E2E_IMAGE=1`, docs/e2e.md "Platform image")
builds the image and runs the migrate job and the three roles from it with these
constraints against Postgres and Temporal. It then runs an agent end to end through them.

## Shared environment

| Variable | Default | Used by |
|---|---|---|
| `TEMPORAL_ADDRESS` | `localhost:7233` | all workers and the gateway |
| `TEMPORAL_NAMESPACE` | `default` | one namespace per environment (design §8.1) |
| `DATABASE_URL` | unset (in-memory registry) | brain, control, gateway: `Fleet::Registry::ActiveRecordStore` when loaded |
| `FLEET_PLATFORM_VALUES` | `deploy/platform/values.yaml` | control and gateway: path to this directory's values file |
| `LOG_LEVEL` | `info` | all |
| `OTEL_EXPORTER_OTLP_ENDPOINT` (or `OTEL_EXPORTER_OTLP_TRACES_ENDPOINT`) | unset (tracing off) | all: OpenTelemetry traces over OTLP/HTTP (protobuf) to this collector (design §17); the other standard `OTEL_EXPORTER_OTLP_*`, `OTEL_BSP_*` and `OTEL_TRACES_SAMPLER*` variables apply |
| `FLEET_OTEL` | unset | `1` turns tracing on with the exporter's default endpoint (`http://localhost:4318`), `0` turns it off whatever else is set |

## `fleet-control` (task queue `control`)

Sandbox lifecycle, Vault run tokens, registry writes, notifications, and the reaper
(design §8.5). Needs cluster and Vault access; nothing else does.

| Variable | Default | Meaning |
|---|---|---|
| `FLEET_SANDBOX_MODE` | `control.sandboxMode` from values (`kubernetes`), else `local` | backend for `sandbox.start` |
| `FLEET_SANDBOX_ROOT` | `/tmp/fleet-sandboxes` | local mode: per-run directories |
| `FLEET_SANDBOX_BIN` | `bin/fleet-sandbox` | local mode: sandbox worker executable |
| `FLEET_SANDBOX_READY_TIMEOUT` | `120` | seconds to wait for the sandbox to become ready |
| `FLEET_SANDBOX_ENV_PASSTHROUGH` | `HTTP_PROXY,HTTPS_PROXY,NO_PROXY,SSL_CERT_FILE` | env names copied from the control process into the sandbox; AWS identity variables are never copied (see "AWS identity") |
| `VAULT_ADDR`, `VAULT_TOKEN` | unset (no run tokens) | control's own Vault identity; per run it writes `fleet-run-<run id>` and issues the run token, and when the plan binds a platform tool service a credential also writes `fleet-tool-<run id>` and `fleet-mint-<run id>` and issues the tool token under the run token (below) |
| `FLEET_TOOL_TOKEN_RECORDS` | `secret/fleet/tool-tokens` | KV v2 path (`<mount>/<path>`) the tool tokens are recorded under until their run ends; same value as the Rails app's (below). No run or tool policy grants it. |
| `FLEET_PLATFORM_MCP_URL` | unset (the catalog's `http://fleet-platform.fleet.svc.cluster.local/mcp`) | where the platform tool service mounts are served; passed to every sandbox, whose MCP client reaches `<url>/<name>`. Sandboxes need a `platformEgress` entry for it. |
| `FLEET_CREDENTIAL_BROKER_URL` | `FLEET_GATEWAY_URL` | the control plane's credential broker each sandbox asks for GitHub tokens (`POST /credentials/github`); the sandbox needs a `platformEgress` entry for it |
| `FLEET_GITHUB_APP_ID`, `FLEET_GITHUB_API_URL`, `FLEET_GITHUB_TOKEN_RECORDS` | unset (no GitHub tokens), `https://api.github.com`, `secret/fleet/github-tokens` | when an app is configured, run teardown revokes the GitHub tokens the broker recorded for the run (same values as the Rails app's, below) |
| `SLACK_BOT_TOKEN`, `SLACK_API_URL` | unset (logger sink) | notifications go to Slack threads when the token is set |
| `APPA_RUNTIME_URL` | unset | local mode: URL of a running OpenAPPA runtime handed to the sandbox |
| `KUBE_CONTEXT` | current context | kubectl context for sandbox pods |
| `KUBE_NAMESPACE` | `sandbox.namespace` from values (`fleet-sandboxes`) | namespace for pods, SAs, NetworkPolicies, Secrets |
| `KUBECTL` | `kubectl` | kubectl binary |
| `FLEET_REAPER_GRACE_SECONDS` | `control.reaperGraceSeconds` (`600`) | grace past `max_wallclock` before the reaper acts |
| `FLEET_TRIGGER_DEDUPE_HOURS` | `168` | control: the reaper prunes trigger-event receipts older than this (keep it equal to the gateway's) |
| `FLEET_REAPER_PENDING_GRACE_MS` | `control.reaperPendingGraceMs` (`600000`) | how long a run may stay `pending` before the reaper checks Temporal and closes it if its workflow is gone |
| `FLEET_GATEWAY_URL`, `FLEET_DATABASE_TRIGGER_SECRET` | unset (database pollers off) | where pollers post events, and the gateway's `database` source secret |
| `FLEET_QUEUE_TRIGGER_SECRET` | unset (queue consumers off) | the gateway's `queue` source secret; with `FLEET_GATEWAY_URL`, control runs one SQS consumer per queue trigger and posts each message to `/webhooks/queue/<team>/<agent>` (design §7.5) |
| `FLEET_QUEUE_SYNC_SECONDS` | `60` | how often the queue consumers re-read the registry for queue triggers |
| `AWS_REGION`, `AWS_ROLE_ARN`, `AWS_WEB_IDENTITY_TOKEN_FILE`, ... | unset | control's own AWS identity for reading SQS queues, the same chain as the brain's (below; session name `fleet-control-<pod name>`); never passed to sandboxes |
| `FLEET_APPA_AUTHORITY_SECRET` | unset (no authority token) | the gateway's `appa` source secret; signs each sandbox's `FLEET_APPA_AUTHORITY_TOKEN` (pods and local), without which the sandbox's authority relay answers 503 and `fleet-approval` consults get no answer |
| `FLEET_APPA_AUTHORITY_URL` | `FLEET_GATEWAY_URL` + `/appa/authority` | where each sandbox's authority relay forwards OpenAPPA consults; the gateway's in-cluster URL (plain HTTP is fine, and the sandbox needs a `platformEgress` entry for it) |
| `FLEET_BOOT_FILE` | unset | file to require first, e.g. `config/environment.rb`; without it `DATABASE_URL` is ignored and the in-memory registry is used |
| `FLEET_SIEM_URL`, `FLEET_SIEM_TOKEN` | unset (SIEM export off) | HTTP collector the audit trail is streamed to as NDJSON, and its bearer token (design §16, `Fleet::Siem`); needs the Postgres registry |
| `FLEET_SIEM_CATEGORIES`, `FLEET_SIEM_KINDS` | `approval,policy,credential,quota,admin,reaper,chargeback`, none | which audit events go: categories (`run` adds the run lifecycle) and extra kinds (`memory_*` style prefixes allowed) |
| `FLEET_SIEM_REDACT`, `FLEET_SIEM_HASH` | `arguments,call.arguments,decision.reason`, `accessor` | detail paths replaced by `[redacted]` and by `sha256:<16 hex>`; secret-named keys and secret-looking values are always redacted |
| `FLEET_SIEM_START` | `latest` | where a destination's cursor starts on its first pass: `latest` sends only audit events after that point (a first deploy does not replay history), `earliest` sends the whole trail; ignored once the cursor exists |
| `FLEET_SIEM_NAME`, `FLEET_SIEM_INTERVAL_MS`, `FLEET_SIEM_BATCH`, `FLEET_SIEM_GAP_GRACE_MS` | `default`, `2000`, `200`, `10000` | cursor name (one per destination), pause between idle passes, records per pass, how long an audit id gap may stay open before it is treated as permanent |
| `FLEET_CHARGEBACK_URL`, `FLEET_CHARGEBACK_TOKEN` | unset (chargeback push off) | finance endpoint each closed chargeback statement is POSTed to, and its bearer token (design §13 "Chargeback", `Fleet::Chargeback`); needs the Postgres registry |
| `FLEET_CHARGEBACK_FORMAT` | `json` | `json` posts the statement document, `csv` its lines as CSV |
| `FLEET_CHARGEBACK_NAME`, `FLEET_CHARGEBACK_INTERVAL_MS`, `FLEET_CHARGEBACK_BATCH` | `default`, `30000`, `10` | cursor name (one per destination), pause between idle passes, statements per pass |

From `values.yaml`: `sandbox.runtimeClasses.strong.runtimeClassName` (an agent with
`isolation: strong` is refused when null), `sandbox.scratch.medium`, `sandbox.image`
(bundle-fetch init container), `sandbox.appaRuntimeImage`, `sandbox.serviceAccountPrefix`,
`sandbox.platformEgress`.

On boot the worker creates the Temporal Schedule `fleet-reaper` (every 5 minutes,
`ReaperWorkflow` on `control`) if it does not exist, and `fleet-dbpoll-sync` (every minute),
which keeps one `fleet-dbpoll:<team>/<agent>:<index>` schedule per database trigger
(design §7.4). Pollers lease `database/creds/<role>` with control's Vault token, so that
token's policy must allow reading the roles named by agents' database credentials.

Control's Vault token issues and ends every run's credentials (design §10), so its policy
needs `auth/token/create` (update and `sudo`: the run token carries policies its parent does
not hold), `auth/token/revoke-accessor` (update), the run's three policies (create, update,
delete), the run's `fleet-tool-<run>` token role (create, update, delete; written per run and
deleted once the tool token exists),
the tool token records, and, with a GitHub App, read and delete on the GitHub token records:

```hcl
path "auth/token/create"                 { capabilities = ["update", "sudo"] }
path "auth/token/revoke-accessor"        { capabilities = ["update"] }
path "auth/token/roles/fleet-tool-*"     { capabilities = ["create", "update", "delete"] }
path "sys/policies/acl/fleet-run-*"      { capabilities = ["create", "update", "delete"] }
path "sys/policies/acl/fleet-tool-*"     { capabilities = ["create", "update", "delete"] }
path "sys/policies/acl/fleet-mint-*"     { capabilities = ["create", "update", "delete"] }
path "secret/data/fleet/tool-tokens/*"     { capabilities = ["create", "update"] }
path "secret/metadata/fleet/tool-tokens/*" { capabilities = ["delete"] }
# with a GitHub App
path "secret/data/fleet/github-tokens/*"     { capabilities = ["read"] }
path "secret/metadata/fleet/github-tokens/*" { capabilities = ["list", "delete"] }
```

The vault client writes policies through `sys/policy/<name>`, which Vault serves from the
same ACL. The run's own policies are generated from the plan (`lib/fleet/vault_policy.rb`):
`fleet-run-<run>` grants `auth/token/lookup-self` and the lease paths of the credentials
bound to servers the sandbox opens itself (team catalog servers and scripts);
`fleet-tool-<run>` grants the lease paths of the credentials bound to platform tool
services (a kubernetes path pins `kubernetes_namespace` to the credential's namespace);
`fleet-mint-<run>` lets the run token create its child through its own run's role,
`auth/token/create/fleet-tool-<run>`, whose `allowed_policies` is `fleet-tool-<run>` alone;
the policy and the role are deleted before the run token reaches the sandbox, so no run
token can mint a tool token for itself later or for another run at any time.

### What the sandbox receives

Both backends deliver the same environment to the sandbox worker:

| Variable | Value |
|---|---|
| `FLEET_RUN_ID`, `FLEET_TASK_QUEUE`, `FLEET_AGENT` | run id, `sandbox-<run_id>`, `team/name` |
| `FLEET_BUNDLE_DIR` | `/bundle` in a pod; `<root>/<run_id>/bundle` locally |
| `FLEET_READY_FILE` | local only: file the worker touches once it polls its queue |
| `FLEET_WALLCLOCK_SECONDS`, `FLEET_FLOW_ENFORCEMENT` | from the plan (`enforce` or `observe`) |
| `TEMPORAL_ADDRESS`, `TEMPORAL_NAMESPACE` | as configured for control |
| `VAULT_ADDR`, `VAULT_TOKEN` | the run token, which leases only what team catalog servers and scripts are bound to; in a pod `VAULT_TOKEN` comes from the per-run Secret `fleet-run-<id>-vault` |
| `FLEET_MCP_RUN_TOKEN` | the run's bearer for the platform tool service mounts, when the plan has one; in a pod from the same Secret. Control keeps only its SHA-256 (`mount_tokens` table) and revokes it at teardown. |
| `FLEET_PLATFORM_MCP_URL` | when set on control (above) |
| `FLEET_SHELL_NETWORK` | `isolated` in a pod: each shell command runs in a network namespace of its own (`unshare --net --map-root-user`), and the shell refuses to run if it cannot create one; `host` for local sandboxes, which share the worker's network (design §9.3) |
| `APPA_RUNTIME_URL` | when set; in a pod the sidecar is `http://127.0.0.1:18787` |
| `FLEET_APPA_AUTHORITY_URL`, `FLEET_APPA_AUTHORITY_TOKEN` | the gateway's authority URL and the run's token (`<run>.<HMAC>`; in a pod from the per-run Secret), for the authority relay the worker serves on `127.0.0.1:18788` when the plan names an authority (`FLEET_APPA_RELAY_HOST`/`FLEET_APPA_RELAY_PORT` move it; the relay listens only while a remedy runs, so local sandboxes sharing a host take turns on one port) |
| `OTEL_EXPORTER_OTLP_ENDPOINT`, `OTEL_EXPORTER_OTLP_TRACES_ENDPOINT`, `FLEET_OTEL`, `OTEL_BSP_*`, `OTEL_TRACES_SAMPLER*`, `OTEL_RESOURCE_ATTRIBUTES`, `OTEL_EXPORTER_OTLP_COMPRESSION`, `OTEL_EXPORTER_OTLP_TIMEOUT` | control's tracing settings, when set (never `OTEL_EXPORTER_OTLP_HEADERS` or certificate paths: sandboxes export unauthenticated, so give the in-cluster collector a `platformEgress` entry) |
| passthrough names | see `FLEET_SANDBOX_ENV_PASSTHROUGH` |

The pod (one per run, labels `fleet.dev/run-id`, `fleet.dev/team`, `fleet.dev/agent`):
`runtimeClassName` from the strong mapping when requested, `runAsNonRoot`,
`readOnlyRootFilesystem`, all capabilities dropped, seccomp `RuntimeDefault`, the bundle
on a read-only emptyDir filled by the `fetch-bundle` init container, a tmpfs at `/tmp`
sized from `sandbox.scratch_bytes`, the `appa-runtime` sidecar (`appa runtime --adapter
kagent`, listening on localhost 18787, its trajectory log on an `appa-state` memory volume,
no credentials; its authority consults go to the sandbox worker's relay on
`127.0.0.1:18788`, which forwards them to the gateway's `/appa/authority` with the run's
token, so the gateway needs no TLS for it, only a `platformEgress` entry), a
per-run ServiceAccount, and a NetworkPolicy that denies ingress and allows DNS plus the
`sandbox.egress` and `platformEgress` entries. The NetworkPolicy is the worker's; shell
commands get none of it, since each runs in an empty network namespace. That needs
unprivileged user namespaces on the nodes and a seccomp profile that lets the non-root
sandbox user call `unshare`: containerd's `RuntimeDefault` profile refuses it without
`CAP_SYS_ADMIN` on some versions, in which case use a `Localhost` profile that allows
`unshare`/`clone` with `CLONE_NEWUSER|CLONE_NEWNET`, or a runtime (gVisor) that implements
them. Without it every shell call fails with "this sandbox cannot give the shell a network
namespace of its own"; nothing else is affected. The agent's scripts MCP server listens on
`http://127.0.0.1:18790/mcp` inside the pod and needs no exposure.

## `fleet-brain` (task queue `brain`)

LLM activities, model router, prompt layout, cost accounting, and the `AgentRunWorkflow`.
Stateless, scaled horizontally, near the registry.

| Variable | Meaning |
|---|---|
| `ANTHROPIC_API_KEY`, `OPENAI_API_KEY` | provider credentials for the router (see `.env.example`) |
| `AWS_REGION` (or `AWS_DEFAULT_REGION`) | Bedrock region; also the STS region for web identity |
| `AWS_ROLE_ARN`, `AWS_WEB_IDENTITY_TOKEN_FILE` | IRSA: set by the EKS webhook from the service account annotation (see "AWS identity" below) |
| `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN` | static keys; win over IRSA when set, so leave them unset on EKS |
| `AWS_CONTAINER_CREDENTIALS_FULL_URI`, `AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE` | EKS Pod Identity, used when neither of the above is set |
| `AWS_ROLE_SESSION_NAME`, `AWS_ENDPOINT_URL_STS` | optional: STS session name (default `fleet-brain-<pod name>`) and STS endpoint (a VPC endpoint) |
| `BEDROCK_API_BASE` | optional Bedrock runtime endpoint override (a VPC endpoint, or the fake LLM in e2e tests) |
| `ANTHROPIC_API_BASE`, `OPENAI_API_BASE`, `FLEET_TRITON_BASE_URL` | optional provider endpoint overrides (a proxy, or the fake LLM in e2e tests) |
| `FLEET_MODEL_CONFIG` | path to the platform model config: aliases and fallbacks, providers including Triton, prices (design §11.2, §11.4, §13; default `lib/fleet/model_config.yaml`) |
| `FLEET_BOOT_FILE` | file to require first, e.g. `config/environment.rb`, so `DATABASE_URL` selects `ActiveRecordStore` |
| `DATABASE_URL` | transcript and ledger |

## AWS identity (IRSA)

Fleet's own processes get AWS access from their pod's service account (design §10,
"Platform identity"). `fleet-brain` calls Bedrock Converse; `fleet-control` reads SQS
queues when queue triggers are on (design §7.5). `fleet-gateway` calls no AWS API, so its
service account needs no role.

`serviceAccounts` in `values.yaml` names one service account per component in the
platform namespace (`serviceAccounts.namespace`, `fleet` by default), each with optional
annotations. To give the brain a role, annotate its account:

```yaml
serviceAccounts:
  brain:
    name: fleet-brain
    annotations:
      eks.amazonaws.com/role-arn: arn:aws:iam::111122223333:role/fleet-brain
```

The EKS pod identity webhook then sets `AWS_ROLE_ARN` and `AWS_WEB_IDENTITY_TOKEN_FILE` on
brain pods and projects a token the kubelet rotates. The brain exchanges that token with
STS `AssumeRoleWithWebIdentity` on first use and refreshes the credentials before they
expire: 5 minutes ahead, or at half-life for short sessions. It logs the source at boot
(`AWS credentials for Bedrock: web identity (role ..., token file ...)`). Do not also set
static `AWS_ACCESS_KEY_ID` keys, because they come first in the chain. EKS Pod Identity
works too: create a pod identity association for `fleet/fleet-brain` instead of the
annotation.

**Trust policy** for the role. Only the brain's service account may assume it:

```json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": { "Federated": "arn:aws:iam::111122223333:oidc-provider/oidc.eks.us-east-1.amazonaws.com/id/EXAMPLED539D4633E53DE1B71EXAMPLE" },
    "Action": "sts:AssumeRoleWithWebIdentity",
    "Condition": { "StringEquals": {
      "oidc.eks.us-east-1.amazonaws.com/id/EXAMPLED539D4633E53DE1B71EXAMPLE:sub": "system:serviceaccount:fleet:fleet-brain",
      "oidc.eks.us-east-1.amazonaws.com/id/EXAMPLED539D4633E53DE1B71EXAMPLE:aud": "sts.amazonaws.com"
    } }
  }]
}
```

**Permissions.** Converse is authorized by `bedrock:InvokeModel` (`ConverseStream` by
`bedrock:InvokeModelWithResponseStream`, which the brain does not use; there is no
separate `bedrock:Converse` action). RubyLLM calls Claude models through their regional
inference profiles (`us.anthropic...`), so allow the profile and the foundation model in
every region the profile routes to. List exactly the models in the platform model config
(`lib/fleet/model_config.yaml`, `FLEET_MODEL_CONFIG`):

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "ConverseThroughInferenceProfiles",
      "Effect": "Allow",
      "Action": ["bedrock:InvokeModel"],
      "Resource": [
        "arn:aws:bedrock:us-east-1:111122223333:inference-profile/us.anthropic.claude-haiku-4-5-20251001-v1:0",
        "arn:aws:bedrock:us-east-1:111122223333:inference-profile/us.anthropic.claude-sonnet-4-5-20250929-v1:0"
      ]
    },
    {
      "Sid": "ProfileTargetModels",
      "Effect": "Allow",
      "Action": ["bedrock:InvokeModel"],
      "Resource": [
        "arn:aws:bedrock:*::foundation-model/anthropic.claude-haiku-4-5-20251001-v1:0",
        "arn:aws:bedrock:*::foundation-model/anthropic.claude-sonnet-4-5-20250929-v1:0"
      ]
    }
  ]
}
```

With a Bedrock VPC endpoint, set `BEDROCK_API_BASE` to it. Set `AWS_ENDPOINT_URL_STS` to an
STS VPC endpoint if pods have no route to the regional STS endpoint.

**Control's role, for queue triggers.** Annotate `serviceAccounts.control` the same way
(trust `system:serviceaccount:fleet:fleet-control`) and allow the three calls a consumer
makes, on the queues agents name (a reviewed list; a wildcard lets any agent PR consume
any queue in the account):

```json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Sid": "QueueTriggers",
    "Effect": "Allow",
    "Action": ["sqs:ReceiveMessage", "sqs:DeleteMessage", "sqs:ChangeMessageVisibility"],
    "Resource": ["arn:aws:sqs:us-east-1:111122223333:payments-disputes"]
  }]
}
```

Add `kms:Decrypt` on the key of an SSE-KMS queue. Give each queue a redrive policy: a
message the gateway refuses for quota stays on the queue and is dead-lettered by it.

**Sandboxes never get this role.** Agents reach AWS only through Vault's AWS secrets engine,
per run (design §10, Phase 3). Several things keep the platform identity away from them:

- Each sandbox runs as its own per-run ServiceAccount (`sandbox.serviceAccountPrefix`) in
  `sandbox.namespace`, created by control without annotations, so the webhook injects
  nothing and no pod identity association can match it.
- `sandbox.namespace` must differ from `serviceAccounts.namespace`, and `fleet-control`
  refuses to start otherwise: in the platform namespace, a sandbox pod could name the
  brain's service account.
- Control never passes an AWS identity variable to a sandbox. That covers the static keys,
  `AWS_ROLE_ARN`, `AWS_WEB_IDENTITY_TOKEN_FILE`, the container-credential variables and the
  profile variables, even when `FLEET_SANDBOX_ENV_PASSTHROUGH` lists them. Local sandboxes
  have them unset, because they would otherwise inherit control's environment.
- The trust policy above accepts only `system:serviceaccount:fleet:fleet-brain`, so a token
  from any other service account cannot assume the role.

Sandbox NetworkPolicies allow only the listed egress, and no generated rule reaches the
node's instance metadata service: a hostname entry (and the DNS rule) opens its port to
`0.0.0.0/0` and `::/0` with `169.254.169.254/32` and `fd00:ec2::254/128` excepted, a CIDR
entry that contains a metadata address excepts it, and an entry naming one is refused
(`Manifests::METADATA_CIDRS`). A NetworkPolicy only works where the CNI enforces it, so
keep IMDS closed to pods at the node level too (IMDSv2 with a hop limit of 1) as defense in
depth.

## `fleet-gateway` (HTTP)

Webhook ingress, `POST /api/runs`, Slack events, approval decisions as workflow signals.

| Variable | Meaning |
|---|---|
| `PORT` | listen port (default 3000; `bin/rails server -p 3000` is the platform image's web command, and the chart sets `PORT` to match) |
| `SLACK_SIGNING_SECRET`, `SLACK_BOT_TOKEN` | Slack app: `/slack/events`, `/slack/interactions`, `/slack/commands` answer 503 until both are set |
| `SLACK_API_URL` | Slack Web API root (default `https://slack.com/api`; e2e points it at a stub) |
| `FLEET_WEBHOOK_SECRETS` | JSON `{source => secret}`, one entry per source: `api` is the bearer token for `POST /api/runs`, signals and chargeback, `alertmanager` and `github` verify those webhooks, `appa` matches control's `FLEET_APPA_AUTHORITY_SECRET`; the `database` entry verifies poller events and matches control's `FLEET_DATABASE_TRIGGER_SECRET`, the `queue` entry verifies queue messages and matches control's `FLEET_QUEUE_TRIGGER_SECRET`. PagerDuty (design §7.6): `pagerduty:<team>/<agent>` holds the signing secret of that agent's PagerDuty v3 webhook subscription (PagerDuty generates one per subscription and shows it once); `pagerduty` is the fallback for agents without their own entry. Add an entry when a team's agent gains a `pagerduty` trigger, and replace it when the subscription's secret is rotated (during rotation PagerDuty signs with both; the gateway accepts either value of the header, but holds only one secret per key) |
| `DATABASE_URL` | trigger log, run lookup, quota ledger |
| `FLEET_PLATFORM_DAILY_USD` | platform daily spend cap across every agent, decimal USD (unset: none); critical triggers bypass it |
| `FLEET_MAX_PARALLEL`, `FLEET_TRIGGER_DEDUPE_HOURS` | gateway-wide `max_parallel` ceiling (default 10) and how long a trigger event id stays claimed (default 168) |

From `values.yaml`: `teams` and `teams_default`, the team spend caps, and each team's
chargeback cost center (design §13).

### Team spend caps

Each entry caps what every agent of one team may use together, settled spend plus open
reservations, per UTC day and month:

```yaml
teams:
  payments:
    daily_usd: 200          # decimal USD, at most six decimals; omit for no daily cap
    monthly_usd: 4000       # omit for no monthly cap
  search:
    daily_usd: 50
    critical_bypass: false  # default true: critical triggers start past the cap
  research: {}              # listed without caps: uncapped even with a teams_default
teams_default:              # optional: teams with no entry get this
  daily_usd: 100
```

A team with neither an entry nor a `teams_default` is not capped. The gateway reads the
file at boot (Rails initializer), so a change needs a gateway restart, and a malformed entry
(a negative or non-numeric amount, more than six decimals, an unknown key, a team name that
is not a valid team, a non-boolean `critical_bypass`) stops it with the file and key path,
for example `values.yaml: teams.payments.daily_usd: "-1" is not a non-negative decimal
amount`. Admission takes the platform, team and agent locks in that order in one
transaction, so replicas cannot together overshoot a cap. A refused trigger answers 503
`quota_exceeded` with the reason (`team payments daily quota $200.000000 exceeded: ...`)
and is recorded as a rejected trigger event; the UI team page shows each team's use against
its caps and its refused triggers.

### Chargeback cost centers

A team entry may also name where its spend is booked in the finance system, with optional
per-agent overrides (an agent's override applies to every run tree it roots, subagents
included):

```yaml
teams:
  payments:
    daily_usd: 200
    cost_center: CC-4100
    agents:
      fraud-review: { cost_center: CC-4180 }
  billing: { cost_center: CC-4200 }   # cost center only: still capped by teams_default
```

A code is letters, digits, space and `._:/-`, at most 64 characters (a YAML number such as
`4100` is read as its text). Spend of a team with no cost center is billed to the team as
unmapped and shown as such in every statement, CSV row (`unmapped=true`) and UI page.
`teams_default` takes caps only. The gateway reads the mapping at boot and applies it when a
month is closed; a closed statement keeps the cost centers it was closed with.

Closing a month and reading statements go through the gateway's `api` bearer secret
(`fleet chargeback close 2026-10`, `GET /api/chargeback/statements?period=2026-10`, design
§13 "Chargeback"); the control worker pushes each closed statement to
`FLEET_CHARGEBACK_URL` (above).

### Web UI (`/ui`, same process)

| Variable | Meaning |
|---|---|
| `FLEET_UI_AUTH` | `oidc` signs users in through an OIDC proxy in front of Rails; anything else uses the shared password |
| `FLEET_UI_PASSWORD` | shared password (HTTP Basic or bearer); its users see every team |
| `FLEET_UI_PROXY_SECRET` | oidc: secret the proxy sends as `X-Fleet-Proxy-Secret`; identity headers are ignored without it |
| `FLEET_UI_PLATFORM_GROUP` | oidc: group that sees every team (default `platform`); other groups are team names |

## `fleet-sandbox` (task queue `sandbox-<run_id>`)

Runs inside the pod (or as a child process of `fleet-control` locally) with the
environment listed above. It never sees the registry or any Temporal queue other than its
own.

## Local development

`bin/dev up` runs the whole platform locally with this environment filled in (README "Run
fleet locally"; `Fleet::Dev::Environment` sets each variable). To run one agent without the
control plane:

```
temporal server start-dev
bin/fleet-control                                     # FLEET_SANDBOX_MODE=local, no Vault
bin/fleet run --local --bundle examples/triage/build --input '{"alert":"x"}' --no-vault
```

`fleet run --local` starts in-process `brain` and `control` workers against the dev
server, spawns `bin/fleet-sandbox` as a child process, and streams the workflow's
`status` query until the run finishes. Remote runs go through the gateway API.

## Platform MCP servers (control plane)

Mounted by the Rails app at `/mcp/<name>` when configured (ADR-0009):

| Variable | Purpose |
|---|---|
| `LOKI_URL`, `LOKI_TENANT`, `LOKI_MAX_BYTES` | Enables `/mcp/loki`. `LOKI_TENANT` is the default `X-Scope-OrgID` when a call carries none. The bearer Loki gets is each run's own bound credential; `LOKI_TOKEN` is read only by the stdio server (`bin/fleet-mcp-loki`). |
| `PROMETHEUS_URL`, `PROMETHEUS_TENANT`, `PROMETHEUS_MAX_BYTES` | Enables `/mcp/prometheus`. `PROMETHEUS_URL` is the HTTP API root including any path prefix (a Mimir or Thanos query frontend's `.../prometheus`); the service appends `/api/v1/...`. `PROMETHEUS_TENANT` is the default `X-Scope-OrgID`, sent only when set or when an agent pins `tenant`. `PROMETHEUS_MAX_BYTES` caps one result (default 32768). Credentials are optional: an agent may bind a kv credential whose secret has `token` (bearer) or `username` and `password` (basic auth); with none bound, calls go out without auth. `PROMETHEUS_TOKEN` or `PROMETHEUS_USERNAME`/`PROMETHEUS_PASSWORD` are read only by the stdio server (`bin/fleet-mcp-prometheus`). |
| `NOTION_DATABASES` (JSON `{template => database id}`), `NOTION_TEMPLATES_DIR`, `NOTION_API_URL` | Enables `/mcp/notion`. The Notion token is each run's own bound credential; `NOTION_TOKEN` is read only by the stdio server (`bin/fleet-mcp-notion`). |
| `PAGERDUTY_API_URL`, `PAGERDUTY_MAX_BYTES` | Enables `/mcp/pagerduty`: `https://api.pagerduty.com`, or `https://api.eu.pagerduty.com` for an account in the EU service region. `PAGERDUTY_MAX_BYTES` caps each answer (default 16384). The API key and the `From` email are each run's own bound kv credential (`token`, `from`); there is no stdio server. |
| `FLEET_K8S_CLUSTERS`, `FLEET_K8S_MAX_BYTES` | Enables `/mcp/kubernetes` (see "Kubernetes clusters" below). `FLEET_K8S_MAX_BYTES` caps each answer (default 65536). Without `FLEET_K8S_CLUSTERS`, `FLEET_K8S_SERVER` and `FLEET_K8S_CA_FILE` describe a single `default` cluster. |
| `FLEET_AWS_REGIONS`, `FLEET_AWS_ENDPOINTS`, `FLEET_AWS_MAX_BYTES` | Enables `/mcp/aws` (see "AWS" below). `FLEET_AWS_REGIONS` is the comma-separated list of regions the service may call; agents narrow it with their `region` pin. `FLEET_AWS_ENDPOINTS` (optional JSON `{service => URL}`, `default` for every service, STS included) points services at VPC endpoints, or every service at a local AWS emulator. `FLEET_AWS_MAX_BYTES` caps each answer (default 32768). |
| `FLEET_PG_HOSTS`, `FLEET_PG_MAX_BYTES`, `FLEET_PG_CONNECT_TIMEOUT_SECONDS`, `FLEET_PG_STATEMENT_TIMEOUT_MS`, `FLEET_PG_LOCK_TIMEOUT_MS`, `FLEET_PG_IDLE_TIMEOUT_MS` | Enables `/mcp/postgres`. `FLEET_PG_HOSTS` is required: the database hosts the service may connect to, comma separated, each `host` or `host:port`, with `*.` for any subdomain (`*.abc123.eu-west-1.rds.amazonaws.com`). A credential whose `target` names another host is refused before its leased password is sent anywhere. The control plane needs network access to those hosts. Every session gets `connect_timeout` (default 10s), `statement_timeout` (default 30000ms; a call may ask for up to 120s), `lock_timeout` (5000ms) and `idle_in_transaction_session_timeout` (60000ms), `TimeZone=UTC` and `application_name` `fleet/<run>/<tool>`; `sslmode` and other libpq options come from the credential's target (use `sslmode=verify-full` in production). `FLEET_PG_MAX_BYTES` caps each answer (default 32768). The database users are each run's own leases from Vault's database engine; docs/author-guide.md has the recommended roles. |
| `FLEET_GITHUB_APP_ID`, `FLEET_GITHUB_APP_KEY`, `FLEET_GITHUB_API_URL`, `FLEET_GITHUB_MAX_BYTES` | Enables `/mcp/github` (see "GitHub credential broker" below): the mount needs the GitHub App, since its tokens are minted by the broker in the same process for each run. `FLEET_GITHUB_MAX_BYTES` caps each answer (default 65536). There is no stdio server. |
| `VAULT_ADDR`, `VAULT_TOKEN`, `FLEET_TOOL_TOKEN_RECORDS` | Where the mounts read a run's tool token (default `secret/fleet/tool-tokens`); the Rails app's Vault token needs `read` on `secret/data/fleet/tool-tokens/*`. Without Vault, calls that need a credential are refused. |

These are platform tool services (ADR-0011). A mount accepts only a live run's mount bearer
(`FLEET_MCP_RUN_TOKEN` in the sandbox): it looks the bearer's SHA-256 up in `mount_tokens`
(migration `20261113120000_create_mount_tokens`), refuses it with 401 when it is unknown or
revoked, its run is closed, or its run's plan has no such tool service, and otherwise hands
the server the run's context. There is no static mount token (`FLEET_MCP_TOKEN` and
`FLEET_MCP_TOKENS` are gone). Each service leases its bound credential with the run's tool
token at first use, so the credential never enters the sandbox.

### Kubernetes clusters

Vault's kubernetes secrets engine returns only a service account token, so where the API
server is and which CA signs it are platform config, per cluster, by name:

```sh
FLEET_K8S_CLUSTERS='{"default": {"server": "https://10.0.0.1:443", "ca_file": "/etc/fleet/k8s/default-ca.crt"},
                     "eu-prod": {"server": "https://eu-prod.k8s.internal", "ca_data": "<base64 PEM>"}}'
```

Set it on the gateway (the Rails app serves the mounts; chart `gateway.env.FLEET_K8S_CLUSTERS`)
and mount any CA files. A kubernetes credential names its cluster (`cluster: eu-prod`; no
`cluster` is `default`), which picks both the entry here and the Vault mount it is leased
from: `kubernetes` for `default`, `kubernetes-<cluster>` for any other, each mount configured
with that cluster's `kubernetes_host` and CA. Control writes the run's policies for that path,
and a sandbox kubeconfig rendered for a script uses the same entry (or the in-cluster API
server when nothing is configured). A credential naming an unknown cluster fails at its first
call with "cluster X is not configured on this platform". `server` may be `http://` only for
development fakes; certificates are always verified against the CA (or the system store).

**RBAC for the Vault roles' service accounts.** Each kubernetes credential's Vault role binds
a service account (`service_account_name`, or one Vault generates from `kubernetes_role_name`
/ `generated_role_rules`); the tool service can do exactly what that account may. Grant the
read role a Role (or ClusterRole for node tools) with what the read tools call, and the write
role only what its approved tools need:

| Tool | API calls (verb resource) |
|---|---|
| `get` | `get`, `list` on the kinds the agent reads (`pods`, `deployments.apps`, ...); `secrets` only if it must see their keys (values are never returned); discovery (`/apis/<group>/<version>`) for unknown kinds is allowed to every authenticated user by default |
| `describe` | `get` on the kind; `get` on its owners (`replicasets.apps`, `deployments.apps`, `statefulsets.apps`, `daemonsets.apps`); `list` `events`; for workloads `list` `replicasets.apps` and `pods` |
| `events` | `list` `events` |
| `pod_status` | `get`, `list` `pods` |
| `rollout_status` | `get` `deployments.apps` / `statefulsets.apps` / `daemonsets.apps`; `list` `replicasets.apps` (Deployments) or `controllerrevisions.apps` (the others) |
| `node_status` | `get`, `list` `nodes` (cluster); `list` `pods` across namespaces (requests on the node) |
| `top` | `get`, `list` `pods.metrics.k8s.io` or `nodes.metrics.k8s.io` |
| `scale` | `get`, `patch` `deployments/scale`, `statefulsets/scale` or `replicasets/scale` (`apps`) |
| `rollout_restart` | `get`, `patch` the workload (`deployments.apps`, `statefulsets.apps`, `daemonsets.apps`) |
| `rollout_undo` | `get`, `patch` the workload; `list` `replicasets.apps` (Deployments) or `controllerrevisions.apps` |
| `cordon`, `uncordon` | `get`, `patch` `nodes` (cluster) |
| `delete_pod` | `get`, `delete` `pods` |
| `drain` | `get`, `patch` `nodes`; `list` `pods` across namespaces; `create` `pods/eviction`; `get` `pods` (waiting for evicted pods to go) |
| `request` | the verbs and resources of the agent's allowlist, nothing more |

For `examples/k8s-alert-triage`: `payments-readonly` gets a Role in `payments` with `get`,
`list` on `pods`, `events`, `deployments`, `replicasets`, `statefulsets`, `daemonsets`,
`controllerrevisions`; `payments-rollback` gets `get`, `patch` on `deployments` and `list`
on `replicasets` in `payments`, and nothing else.

### AWS

The `aws` service calls AWS with each run's STS credentials from Vault's AWS secrets engine
(`aws/creds/<role>`, design §10), signed per call; the Rails app needs no AWS identity of
its own for it, only network reach to the regional endpoints (or VPC endpoints through
`FLEET_AWS_ENDPOINTS`): `sts`, `monitoring` (CloudWatch), `cloudtrail`, `ec2`, `rds`,
`ecs`, `autoscaling`, `elasticloadbalancing`, and `health.us-east-1.amazonaws.com` (AWS
Health has one endpoint, and needs a Business, Enterprise On-Ramp or Enterprise Support
plan). The service gems are loaded on the first call.

**Vault roles.** Configure the engine once (`vault write aws/config/root ...`, with keys or
a role that may `sts:AssumeRole` the roles below) and give each agent credential its own
role of `credential_type=assumed_role`, one IAM role per role, so a read credential and a
write credential are separate IAM principals:

```sh
vault write aws/roles/payments-aws-ro credential_type=assumed_role \
  role_arns=arn:aws:iam::111122223333:role/fleet-payments-aws-ro default_sts_ttl=900 max_sts_ttl=3600
vault write aws/roles/payments-aws-scale credential_type=assumed_role \
  role_arns=arn:aws:iam::111122223333:role/fleet-payments-aws-scale default_sts_ttl=900 max_sts_ttl=3600
```

Each IAM role's trust policy names the principal Vault's root configuration uses, and its
permissions are what the tools below call; nothing else. The service also calls
`sts:GetCallerIdentity` with every credential (no permission needed) to check the account an
agent pins.

| Tool | IAM actions |
|---|---|
| `cloudwatch_metrics` | `cloudwatch:GetMetricData` |
| `cloudwatch_alarms` | `cloudwatch:DescribeAlarms` |
| `describe` | `ec2:DescribeInstances`; `rds:DescribeDBInstances`; `ecs:ListServices`, `ecs:DescribeServices`; `autoscaling:DescribeAutoScalingGroups`; `elasticloadbalancing:DescribeTargetGroups`, `elasticloadbalancing:DescribeTargetHealth`, `elasticloadbalancing:DescribeTags` (only the kinds the agent uses) |
| `cloudtrail_events` | `cloudtrail:LookupEvents` |
| `health_events` | `health:DescribeEvents`, `health:DescribeEventDetails` |
| `set_desired_capacity` (write role) | `autoscaling:DescribeAutoScalingGroups`, `autoscaling:SetDesiredCapacity`, best scoped by `aws:ResourceTag` or the group ARN |
| `call` | the agent's allowlisted operations: reads on the read role, writes on the write role |

For a role scoped to some groups, condition `autoscaling:SetDesiredCapacity` on
`autoscaling:ResourceTag/team` and pin the same tag in the agent (`resources: { tags: ... }`):
IAM is the boundary, the pin keeps the agent from trying.

## GitHub credential broker (control plane)

`POST /credentials/github` mints a run's GitHub App installation tokens (design §10, "GitHub
broker"). It answers 503 until an app and Vault are configured:

| Variable | Purpose |
|---|---|
| `FLEET_GITHUB_APP_ID` | The app's id (the JWT issuer). |
| `FLEET_GITHUB_APP_KEY` | KV path (`<mount>/<path>`, as `vault kv get` takes it) of the app's PEM private key, under key `private_key`. |
| `FLEET_GITHUB_API_URL`, `FLEET_GITHUB_HOST` | API root and git host; default `https://api.github.com` and `github.com` (set both for GitHub Enterprise). |
| `FLEET_GITHUB_TOKEN_RECORDS` | KV path minted tokens are recorded under until their run ends; default `secret/fleet/github-tokens`. No run policy grants it. |
| `VAULT_ADDR`, `VAULT_TOKEN` | The broker's Vault identity: read on the key, create/read on the records (`<mount>/data/<records>/*`). |

The app needs the repository permissions agents request and an installation on each owner
whose repositories agents name.

**The `github` tool service** (`/mcp/github`) mints through the same broker, in the Rails
process, without a run token: the run comes from its mount bearer, and the credential must be
bound to the `github` tool service in the run's plan. A read call gets a token with every
permission narrowed to `read` (recorded as `<credential>.read`), a write call the
credential's declared permissions; teardown revokes both. Metadata read is implied for every
token. Grant the app, and declare on the agents' credentials, what their tools need:

| Tool | Repository permission (access) |
|---|---|
| `get_pr`, `list_prs`, `pr_diff` | `pull_requests` (read) |
| `list_commits`, `compare`, `get_file`, `search_code` | `contents` (read) |
| `list_workflow_runs` | `actions` (read) |
| `get_check_runs` | `checks` (read) |
| `get_issue`, `list_issues` | `issues` (read); a pull request by number also needs `pull_requests` (read) |
| `comment` | `issues` (write) on an issue; `pull_requests` (write) on a pull request |
| `create_issue`, `add_labels` | `issues` (write) (`pull_requests` (write) to label a pull request) |
| `create_pr` | `contents` (write) for the branch and commit, `pull_requests` (write) for the PR; `workflows` (write) if it touches `.github/workflows/` |
| `rerun_workflow` | `actions` (write) |
| `merge_pr` | `contents` (write), `pull_requests` (write) |
| `request` | whatever the allowlisted endpoints need |

GitHub code search (`search_code`) also requires the repository to be indexed; on GitHub
Enterprise Server set `FLEET_GITHUB_API_URL` to `https://<host>/api/v3`.
