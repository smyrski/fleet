# typed: strict
# frozen_string_literal: true

require "fleet/rollout/router"
require "fleet/rollout/criteria"
require "fleet/rollout/manager"

module Fleet
  # Canary rollouts (design §6 "Rollout"): which version a trigger runs, the automatic
  # promotion and rollback criteria, and the manager every caller changes versions through.
  module Rollout
  end
end
