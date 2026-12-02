# typed: strict
# frozen_string_literal: true

require "fleet/agent_test/case"
require "fleet/agent_test/matcher"
require "fleet/agent_test/script"
require "fleet/agent_test/activities"
require "fleet/agent_test/expectations"
require "fleet/agent_test/runner"
require "fleet/agent_test/recorder"
require "fleet/agent_test/judge"
require "fleet/agent_test/eval"

module Fleet
  # `fleet test`: an agent's test cases run against fixtures through the real workflow
  # (design §15).
  module AgentTest
  end
end
