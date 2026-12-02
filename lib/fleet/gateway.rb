# typed: strict
# frozen_string_literal: true

require "fleet/gateway/alertmanager"
require "fleet/gateway/auth"
require "fleet/gateway/config"
require "fleet/gateway/grafana"
require "fleet/gateway/http_error"
require "fleet/gateway/ids"
require "fleet/gateway/ingress"
require "fleet/gateway/launcher"
require "fleet/gateway/pagerduty"
require "fleet/gateway/pagerduty_ingress"
require "fleet/gateway/queue_message"
require "fleet/gateway/rate_limiter"
require "fleet/gateway/resolve"
require "fleet/gateway/run_workflow"
require "fleet/gateway/runtime"
require "fleet/gateway/team_caps"
require "fleet/gateway/trigger_limits"
require "fleet/rollout"

module Fleet
  # Ingress for every trigger source (design §7). The HTTP surface lives in the Rails
  # application (app/controllers); this namespace holds the framework-free domain logic:
  # source authentication, Alertmanager, Grafana and PagerDuty normalization, rate limiting, trigger
  # acceptance and resolve handling, and the Temporal launcher.
  module Gateway
  end
end
