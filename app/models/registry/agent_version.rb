# typed: strict
# frozen_string_literal: true

module Registry
  # One built agent bundle; `plan` is the RunPlan as JSON. Natural key: team, name, bundle_hash.
  class AgentVersion < Row
    self.table_name = "agent_versions"
  end
end
