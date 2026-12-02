# ADR-0006: Temporal Ruby SDK coverage spike results

- **Status:** Accepted
- **Date:** 2026-10-31

## Context

ADR-0001 commits to Ruby. The design relies on these Temporal features: child workflows
with parent close policy, signals, queries, updates, continue-as-new with signal draining,
worker versioning, a custom payload codec, activity heartbeats and cancellation, Schedules,
and routing activities to a per-run task queue.

`spike/temporal/run.rb` exercises each against a local `temporal server start-dev`
(server 1.32.0, CLI 1.9.1) using `temporalio` 1.10.1 on Ruby 3.4.12. It runs in CI on
every PR.

## Decision

The Temporal Ruby SDK covers everything the design needs. No wrappers are required.

| Feature | Result | Notes |
|---|---|---|
| Signals | native | `workflow_signal` + `wait_condition`; signals seen by a mid-run query and in the final result. |
| Queries | native | `workflow_query` and `workflow_query_attr_reader`. |
| Updates + validator | native | `workflow_update` returns a value; `workflow_update_validator` rejection surfaces as `WorkflowUpdateFailedError` on the client. |
| Child workflow result | native | `execute_child_workflow` returns the child's result. |
| Parent close policy TERMINATE | native | Terminating the parent terminated a long-running child. Default policy is already TERMINATE. |
| Continue-as-new + signal carry-over | native | 4 signals across 3 runs, none lost; `all_handlers_finished?` drains handlers; `current_history_length` and `continue_as_new_suggested` available for the compaction trigger. |
| `patched` code versioning | native | New branch taken and a marker recorded. |
| Custom payload codec | native, one option | `Converters::PayloadCodec` subclass; history payloads carried the custom encoding and no plaintext. Workers running workflows on threads must pass `workflow_payload_codec_thread_pool`. |
| Activity heartbeat + cancellation | native | Cancel delivered via heartbeat; SDK raises `CanceledError` in the activity thread; `WAIT_CANCELLATION_COMPLETED` makes the workflow wait for acknowledgement. The activity's own error message is replaced by the canonical cancel failure, so beat counts go in heartbeat details or logs, not the error. |
| Per-run task queue routing | native | `execute_activity(..., task_queue:)` ran on a second worker's queue. This is the sandbox-worker pattern. |
| Schedules | native | `create_schedule` with an interval spec, `trigger_immediately`, describe, delete. |
| Worker deployment versioning | native, server flags | `DeploymentOptions` with `use_worker_versioning` and `PINNED`; the workflow observed its deployment version. The server needs `frontend.enableDeploymentVersions` and `system.enableDeploymentVersions`; the current version is set with the CLI because the Ruby client has no worker-deployment API yet. |

## Consequences

- Self-hosted Temporal (ADR-0002) must enable deployment versioning in dynamic config.
- The brain and control workers set `workflow_payload_codec_thread_pool`.
- Setting the current deployment version is a CI/CD step using the `temporal` CLI until
  the Ruby client gains the API.
- The spike stays in CI as a regression check against SDK and server upgrades.
