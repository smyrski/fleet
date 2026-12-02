# typed: strict
# frozen_string_literal: true

require "fleet/mcp/aws/server"

module Fleet
  module MCP
    # The `aws` platform tool service (ADR-0011 §2, design §9.2): CloudWatch, CloudTrail, AWS
    # Health and resource state, one approved write (an Auto Scaling group's desired capacity)
    # and an allowlisted generic `call`, with the run's STS credentials from Vault's AWS engine.
    # The service gems are loaded on the first call that needs them. Files:
    #
    #   aws/server.rb    MCP tools from the catalog entry; configuration; per-call dispatch
    #   aws/scope.rb     the call against the run's plan: lease, region, account, resource pins
    #   aws/services.rb  the services, their SDK clients (required lazily), error mapping
    #   aws/shape.rb     rows, times, YAML, output cap; tool-argument times
    #   aws/reads.rb     cloudwatch_metrics, cloudwatch_alarms, cloudtrail_events, health_events
    #   aws/describe.rb  describe (EC2, RDS, ECS, Auto Scaling, target health)
    #   aws/writes.rb    set_desired_capacity
    #   aws/call.rb      the allowlisted generic call and its parameter mapping
    #
    # Always `::Aws` for the SDK inside Fleet::MCP: a bare `Aws` here is this module.
    module Aws
    end
  end
end
