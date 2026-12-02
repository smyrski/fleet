---
name: loki-query-patterns
description: "LogQL recipes for the payments namespace: selectors, error filters, crash tails and rate checks."
---

# Loki query patterns for payments

The tenant is pinned to `payments`; never pass one yourself. Prefer narrow selectors and a
`limit` of 200 for a first look; widen only when the first result is empty.

## Last lines of a failing container

```
{namespace="payments", pod="<pod>", container="<container>"}
```

Use `start: "-30m"` and `limit: 200`. Loki returns newest last, so the crash reason is
usually in the final 20 lines.

## Errors across all replicas of a deployment

```
{namespace="payments", app="<app>"} |= "level=error"
```

Our services log logfmt. Use `| logfmt | level="error"` when you need a parsed field; use
the plain `|=` filter when you only need to know whether errors exist.

## Out-of-memory and restarts

```
{namespace="payments", app="<app>"} |~ "(?i)(out of memory|OOMKilled|killed process)"
```

Kubelet OOM kills are not in the container's own logs; confirm with
`kubectl describe pod` and look for `Reason: OOMKilled` and `Exit Code: 137`.

## Dependency failures

```
{namespace="payments", app="<app>"} |~ "(connection refused|i/o timeout|no such host|503)"
```

Pull the hostname out of the matching lines; it tells you which upstream is unhealthy.

## Label discovery

Use `loki__label_values` with `label: "app"` and `selector: "{namespace=\"payments\"}"`
when the alert does not carry an `app` label.

## Rates (for severity)

```
sum(rate({namespace="payments", app="<app>"} |= "level=error" [5m]))
```

Compare against the same query with `|= "level=info"` to get an error ratio. Above 5% is
customer-visible for the checkout path.
