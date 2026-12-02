# typed: strict
# frozen_string_literal: true

require "json"
require "uri"
require "sorbet-runtime"
require "fleet/mcp/run_context"
require "fleet/mcp/service_credentials"

module Fleet
  module MCP
    module Postgres
      class Error < StandardError; end

      # The credential one call runs with: the run's lease (`username`, `password`) and the
      # credential's credential-free `target` from the plan.
      class Credential < T::Struct
        const :lease, Lease
        const :target, String
      end

      # One tool call as the run's plan allows it (ADR-0011 §3): the call is checked against
      # the plan (allowed tool, pinned and enum arguments); its credential is the one the plan
      # binds to the tool, leased with the run's tool token, and its target must be one the
      # agent pinned; its schemas are the ones the agent pinned.
      #
      # Pins (constraints_schema): `target` (a target URL or host:port/db; a list makes it an
      # enum) must match the bound credential's target, and `schema` (a name, or a list as an
      # enum) confines `tables` and `describe_table` and becomes the search_path of `query`,
      # `explain` and `execute`. The schema pin narrows what the agent looks at; the role's
      # grants are the access control.
      class Scope
        extend T::Sig

        sig { returns(String) }
        attr_reader :tool

        sig { returns(T::Hash[String, T.untyped]) }
        attr_reader :args

        sig { returns(RunContext) }
        attr_reader :context

        sig { params(context: RunContext, tool: String, args: T::Hash[T.untyped, T.untyped]).void }
        def initialize(context:, tool:, args:)
          @context = context
          @tool = tool
          @args = T.let(JSON.parse(JSON.generate(args)), T::Hash[String, T.untyped])
        end

        # Refuses a call outside the run's plan (RunContext#check!).
        sig { void }
        def check!
          @context.check!(@tool, @args)
        end

        sig { returns(String) }
        def label
          "postgres.#{@tool}"
        end

        # What pg_stat_activity shows for this call's session (Postgres keeps 63 bytes).
        sig { returns(String) }
        def application_name
          "fleet/#{@context.run_id}/#{@tool}"
        end

        # The schemas the agent confined this tool to (its pin, or its enum); nil for any.
        sig { returns(T.nilable(T::Array[String])) }
        def schemas
          confined("schema")
        end

        # `name` when the agent may use it, else Refused.
        sig { params(name: String).returns(String) }
        def schema!(name)
          allowed = schemas
          return name if allowed.nil? || allowed.include?(name)

          raise RunContext::Refused, "#{label}: schema #{name} is outside this agent's schemas (#{allowed.join(', ')})"
        end

        # The search_path a statement runs with: the agent's schemas, else the call's
        # `schema`, else the role's own.
        sig { returns(T.nilable(T::Array[String])) }
        def search_path
          schemas || @args["schema"]&.then { |s| [schema!(s.to_s)] }
        end

        # The bound credential for this call (`risk` as RunContext#credentials_for), leased at
        # first use, with its target held to the agent's pin and the call's `target`.
        sig { params(risk: T.nilable(String)).returns(Credential) }
        def credential(risk: nil)
          lease = @context.lease(@tool, @args, risk: risk)
          target = T.must(@context.plan.credentials.find { |c| c.name == lease.name }).target
          raise Lease::Error, "database credential #{lease.name} needs a target" if target.nil?

          check_target!(lease.name, target)
          Credential.new(lease: lease, target: target)
        end

        # A write's effect, at most once per approval (RunContext#once).
        sig { params(block: T.proc.returns(String)).returns(String) }
        def write(&block)
          @context.once(@tool, @args) { block.call }
        end

        # A target as host:port/db, so a pin may name it with or without scheme and options.
        sig { params(target: String).returns(String) }
        def self.key(target)
          uri = URI.parse(target.include?("://") ? target : "postgres://#{target}")
          "#{uri.host}:#{uri.port || 5432}/#{uri.path.to_s.delete_prefix('/')}"
        rescue URI::InvalidURIError
          target
        end

        private

        sig { params(name: String, target: String).void }
        def check_target!(name, target)
          key = Scope.key(target)
          wanted = @args["target"]
          if !wanted.nil? && Scope.key(wanted.to_s) != key
            raise RunContext::Refused,
                  "#{label}: credential #{name} is for target #{key}, not #{Scope.key(wanted.to_s)}"
          end

          allowed = confined("target")
          return if allowed.nil? || allowed.any? { |t| Scope.key(t) == key }

          raise RunContext::Refused, "#{label}: credential #{name}'s target #{key} is outside this agent's targets " \
                                     "(#{allowed.map { |t| Scope.key(t) }.join(', ')})"
        end

        # The values the agent allowed for an argument: its pin, or its enum; nil for any.
        sig { params(name: String).returns(T.nilable(T::Array[String])) }
        def confined(name)
          schema = T.must(@context.tool_schema(@tool)) # check! refused a tool the plan lacks
          pinned = schema.pinned_arguments[name]
          return Array(pinned).map(&:to_s) unless pinned.nil?

          allowed = schema.input_schema.dig("properties", name, "enum")
          allowed.is_a?(Array) ? allowed.map(&:to_s) : nil
        end
      end
    end
  end
end
