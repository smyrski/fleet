# Self-hosted Temporal

Per ADR-0002. Uses the official `temporalio/temporal` Helm chart with Postgres persistence,
mTLS, one Temporal namespace per environment, and a codec server for the UI.

> Verify every key in `values.yaml` against the chart version pinned in `Chart.lock` before
> the first install. The chart's TLS and persistence keys have moved between releases.

## Prerequisites

- Kubernetes cluster with a default StorageClass
- cert-manager (issues the internode, frontend, and worker client certificates)
- A Postgres instance (in-cluster via the chart's bundled Postgres for dev; managed Postgres
  for staging and prod). Two databases: `temporal` and `temporal_visibility`.

## Install

```sh
helm repo add temporalio https://go.temporal.io/helm-charts
kubectl create namespace temporal
kubectl apply -f certs.yaml                 # cert-manager Issuer + Certificates
helm upgrade --install temporal temporalio/temporal \
  --namespace temporal \
  --version <pinned> \
  -f values.yaml \
  -f values-<env>.yaml
```

Then create the per-environment Temporal namespaces:

```sh
temporal operator namespace create --namespace fleet-dev     --retention 30d \
  --address temporal-frontend.temporal:7233 --tls-cert-path ... --tls-key-path ...
temporal operator namespace create --namespace fleet-staging --retention 90d ...
temporal operator namespace create --namespace fleet-prod    --retention 90d ...
```

## Certificates

`certs.yaml` defines:

| Certificate | Used by | Notes |
|---|---|---|
| `temporal-internode` | history, matching, frontend, worker services | Server-to-server mTLS. |
| `temporal-frontend` | frontend service | Presented to clients. |
| `fleet-worker-client` | brain and control workers | Client cert; CN maps to a Temporal authorizer role. |
| per-run sandbox certs | sandbox pods | Issued by the control worker at `sandbox.start` from a short-lived cert-manager Certificate, SAN carries the run id; the authorizer restricts the identity to task queue `sandbox-<run_id>`. |

The task-queue restriction needs a custom `ClaimMapper` and `Authorizer` plugin in the
Temporal server image (Go). That is Phase 1 work; Phase 0 installs with mTLS and the
default authorizer and records the plugin as required in ADR-0002's consequences.

## Codec server

Payloads in history are encrypted by the Fleet payload codec (`workers/codec`). The Temporal
UI calls the codec server to display them. `codec-server.yaml` deploys it next to the UI;
the UI gets `TEMPORAL_CODEC_ENDPOINT` set to it and passes the operator's OIDC token so the
codec server can enforce who may decrypt which namespace.

## Sizing (initial)

| Setting | Dev | Staging / Prod |
|---|---|---|
| `numHistoryShards` | 512 | 4096 (cannot change after install) |
| history replicas | 1 | 3 |
| matching replicas | 1 | 3 |
| frontend replicas | 1 | 3 |
| Postgres | chart-bundled | managed, 4 vCPU to start |

## Local development

No cluster needed: `temporal server start-dev` (SQLite, UI on :8233). The spike and tests
use this.
