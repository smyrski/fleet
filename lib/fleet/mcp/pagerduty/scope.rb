# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/mcp/run_context"

module Fleet
  module MCP
    module Pagerduty
      # The PagerDuty services and escalation policies a run may touch, from the agent's
      # pins (`constraints:` on the `pagerduty` entry, design §9.2): `service_id` and
      # `escalation_policy_id`, pinned to one value or constrained to a list. The scope is
      # the server's, not one tool's: a pin on any pagerduty tool of the run scopes every
      # pagerduty tool to the union of the pinned values, so pinning `incidents` alone cannot
      # leave `incident` reading other services. Pin with `"*"` to say so plainly. nil means
      # unpinned.
      #
      # The pin applies to what a call reaches, not only to its arguments: an incident read
      # or changed by id is fetched first and refused unless its service is in scope, a list
      # is filtered to the scope, and an escalation policy is in scope when it is pinned or,
      # when only services are pinned, when it is the escalation policy of a pinned service.
      class Scope
        extend T::Sig

        SERVICE = "service_id"
        POLICY = "escalation_policy_id"

        sig { returns(T.nilable(T::Array[String])) }
        attr_reader :services

        sig { returns(T.nilable(T::Array[String])) }
        attr_reader :policies

        sig { params(services: T.nilable(T::Array[String]), policies: T.nilable(T::Array[String])).void }
        def initialize(services: nil, policies: nil)
          @services = services
          @policies = policies
        end

        # The scope the run's plan pins for this server's tools.
        sig { params(context: RunContext).returns(Scope) }
        def self.from(context)
          tools = context.plan.tools.select { |t| t.server == context.server }
          new(services: pinned(tools, SERVICE), policies: pinned(tools, POLICY))
        end

        sig { params(tools: T::Array[Contracts::ToolSchema], name: String).returns(T.nilable(T::Array[String])) }
        def self.pinned(tools, name)
          constrained = tools.select { |t| t.pinned_arguments.key?(name) || !enum_of(t, name).nil? }
          return nil if constrained.empty?

          constrained.flat_map do |tool|
            tool.pinned_arguments.key?(name) ? [tool.pinned_arguments[name]] : Array(enum_of(tool, name))
          end.map(&:to_s).uniq
        end

        # The enum the agent's list constraint put on `name` in the tool's schema, if any.
        sig { params(tool: Contracts::ToolSchema, name: String).returns(T.nilable(T::Array[T.untyped])) }
        def self.enum_of(tool, name)
          property = (tool.input_schema["properties"] || {})[name]
          property.is_a?(Hash) ? property["enum"] : nil
        end

        sig { returns(T::Boolean) }
        def services_pinned?
          !@services.nil?
        end

        sig { params(id: T.nilable(String)).returns(T::Boolean) }
        def service?(id)
          list = @services
          list.nil? || list.include?(id.to_s)
        end

        # Refuses a service outside the scope.
        sig { params(id: T.nilable(String)).void }
        def service!(id)
          return if service?(id)

          raise RunContext::Refused, "pagerduty: service #{id} is not one this agent may use " \
                                     "(pinned: #{Array(@services).join(', ')})"
        end

        # Refuses an incident (a v2 incident object) on a service outside the scope; its
        # content is never returned.
        sig { params(incident: T::Hash[String, T.untyped]).void }
        def incident!(incident)
          return if service?(incident.dig("service", "id"))

          raise RunContext::Refused, "pagerduty: incident #{incident['id']} is on a service this agent may not use " \
                                     "(pinned: #{Array(@services).join(', ')})"
        end

        # Refuses an escalation policy outside the scope. `service_policies` yields the
        # escalation policies of the pinned services; it is called only when needed.
        sig { params(id: String, service_policies: T.proc.returns(T::Array[String])).void }
        def policy!(id, &service_policies)
          allowed = @policies
          return if allowed&.include?(id)
          return if allowed.nil? && (@services.nil? || service_policies.call.include?(id))

          raise RunContext::Refused, "pagerduty: escalation policy #{id} is not one this agent may use"
        end
      end
    end
  end
end
