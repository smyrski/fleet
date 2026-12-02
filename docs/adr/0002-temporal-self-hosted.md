# ADR-0002: Temporal is self-hosted on Kubernetes

- **Status:** Accepted
- **Date:** 2026-10-31

## Context

Temporal Cloud reduces operations; self-hosting keeps workflow history, transcripts, and
credential metadata inside our network.

## Decision

Self-host Temporal on the platform Kubernetes cluster using the official Helm chart, with
Postgres persistence, mTLS between workers and the frontend, one namespace per environment,
and a codec server for the Temporal UI. Per-run sandbox workers receive a client certificate
restricted to their own task queue.

## Consequences

- We operate Temporal: upgrades, Postgres sizing, history shard count chosen up front.
- Payload encryption via the codec server is mandatory from day one.
- Local development uses `temporal server start-dev`.
