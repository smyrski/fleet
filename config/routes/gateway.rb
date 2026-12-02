# typed: false
# frozen_string_literal: true

# Gateway (design §7): health, webhook ingress, run API, signals.
get "/healthz", to: "gateway/health#show"
post "/webhooks/alertmanager/:team/:agent", to: "gateway/webhooks#alertmanager", constraints: { agent: %r{[^/]+} }
post "/webhooks/grafana/:team/:agent", to: "gateway/webhooks#grafana", constraints: { agent: %r{[^/]+} }
post "/webhooks/pagerduty/:team/:agent", to: "gateway/webhooks#pagerduty", constraints: { agent: %r{[^/]+} }
post "/webhooks/generic/:team/:agent", to: "gateway/webhooks#generic", constraints: { agent: %r{[^/]+} }
post "/webhooks/database/:team/:agent", to: "gateway/webhooks#database", constraints: { agent: %r{[^/]+} }
post "/webhooks/queue/:team/:agent", to: "gateway/webhooks#queue", constraints: { agent: %r{[^/]+} }
post "/api/runs", to: "gateway/runs#create"
get "/runs/:run_id", to: "gateway/runs#show", constraints: { run_id: %r{[^/]+} }
post "/runs/:run_id/signals/:name", to: "gateway/signals#create", constraints: { run_id: %r{[^/]+} }
# Rollouts (design §6): the agent's version and canary, manual decisions, break-glass pin.
get "/api/agents/:team/:agent/rollout", to: "gateway/rollouts#show", constraints: { agent: %r{[^/]+} }
post "/api/agents/:team/:agent/rollout/promote", to: "gateway/rollouts#promote", constraints: { agent: %r{[^/]+} }
post "/api/agents/:team/:agent/rollout/rollback", to: "gateway/rollouts#rollback", constraints: { agent: %r{[^/]+} }
post "/api/agents/:team/:agent/pin", to: "gateway/rollouts#pin", constraints: { agent: %r{[^/]+} }
