# typed: strict
# frozen_string_literal: true

module Registry
  # One canary rollout of an agent (design §6); `spec` is the RolloutSpec as JSON.
  class Rollout < Row
    self.table_name = "rollouts"
    self.primary_key = "id"
  end
end
