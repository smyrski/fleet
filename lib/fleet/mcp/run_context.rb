# typed: strict
# frozen_string_literal: true

require "json"
require "time"
require "sorbet-runtime"
require "fleet/contracts"
require "fleet/registry/records"
require "fleet/registry/store"
require "fleet/mcp/service_credentials"

module Fleet
  module MCP
    # What a platform tool service knows about the run behind one request (ADR-0011,
    # design §9.2): the SDK the servers in the tool catalog are written against. The mount
    # (Fleet::MCP::Mounts) resolves the sandbox's run-scoped bearer to its run and hands the
    # server one RunContext per request as the MCP `server_context.auth_info`:
    #
    #   ::MCP::Tool.define(name: "rollout_undo", input_schema: ...) do |server_context:, **args|
    #     ctx = Fleet::MCP::RunContext.require!(server_context)
    #     ctx.check!("rollout_undo", args)                # tool allowed, pins and enums held
    #     ctx.once("rollout_undo", args) do               # an approved call runs once
    #       lease = ctx.lease("rollout_undo", args)       # the bound credential, at first use
    #       KubeClient.new(token: lease.value, namespace: lease.fields["namespace"]).undo(args)
    #     end
    #   end
    #
    # The binding comes from the plan the run's sandbox started with, never from the
    # request: `credentials_for` is the server's read binding for a read tool and its write
    # binding, when it has one, for a write or destructive tool.
    #
    # An approval-gated credential is leased only for a call that consumes its single-use
    # approval token (Registry::ApprovalTokens): control issued it when a person granted the
    # approval, bound to this run, this tool call id, this tool and these arguments, and the
    # sandbox sends it with that one call (X-Fleet-Approval-Token, with X-Fleet-Tool-Call and
    # the activity's X-Fleet-Idempotency-Key). The first use consumes it; a Temporal retry of
    # the same activity attempt (same idempotency key) is recognised and `once` hands back
    # what the first attempt returned instead of acting again; any other use is refused.
    class RunContext
      extend T::Sig

      # A call the run's plan does not allow. The server answers it as a tool error.
      class Refused < StandardError; end

      # The server's credential names, by tool kind.
      class Binding < T::Struct
        const :read, T::Array[String]
        const :write, T::Array[String]
      end

      # What the sandbox sent about the call: the model's tool call id, the call's approval
      # token and the tool.invoke activity's idempotency key. Never printed.
      class CallInfo < T::Struct
        const :id, T.nilable(String), default: nil
        const :approval_token, T.nilable(String), default: nil
        const :idempotency_key, T.nilable(String), default: nil
      end

      sig { returns(String) }
      attr_reader :run_id

      sig { returns(String) }
      attr_reader :server

      sig { returns(Contracts::RunPlan) }
      attr_reader :plan

      sig do
        params(run_id: String, server: String, plan: Contracts::RunPlan, call: CallInfo, store: Registry::Store,
               credentials: T.nilable(ServiceCredentials), clock: T.proc.returns(Time)).void
      end
      def initialize(run_id:, server:, plan:, call:, store:, credentials:, clock: -> { Time.now.utc }) # rubocop:disable Metrics/ParameterLists
        @run_id = run_id
        @server = server
        @plan = plan
        @call = call
        @store = store
        @credentials = credentials
        @clock = clock
        @consumption = T.let(nil, T.nilable(Registry::ApprovalTokens::Consumption))
      end

      sig { returns(T.nilable(String)) }
      def call_id
        @call.id
      end

      # The RunContext a mount attached to this request, or nil (a stdio server, a spec).
      sig { params(server_context: T.untyped).returns(T.nilable(RunContext)) }
      def self.from(server_context)
        info = server_context.respond_to?(:auth_info) ? server_context.auth_info : nil
        info.is_a?(RunContext) ? info : nil
      end

      # Like `from`, for a server that only runs behind a mount.
      sig { params(server_context: T.untyped).returns(RunContext) }
      def self.require!(server_context)
        from(server_context) || raise(Refused, "this tool serves runs only, through the platform mount")
      end

      # When the run started (ISO 8601), or nil when the registry has no such run.
      sig { returns(T.nilable(String)) }
      def started_at
        @store.get_run(@run_id)&.started_at
      end

      sig { returns(T.nilable(Contracts::McpServerSpec)) }
      def spec
        @plan.mcp_servers.find { |s| s.name == @server }
      end

      sig { returns(Binding) }
      def binding
        mine = spec
        Binding.new(read: mine&.credentials || [], write: mine&.write_credentials || [])
      end

      # The plan's schema for `tool` of this server, or nil when the run may not call it.
      sig { params(tool: String).returns(T.nilable(Contracts::ToolSchema)) }
      def tool_schema(tool)
        @plan.tools.find { |t| t.server == @server && t.name == "#{@server}__#{tool}" }
      end

      # The scalar arguments the agent pinned for `tool` (`constraints:`, design §9.2).
      sig { params(tool: String).returns(T::Hash[String, T.untyped]) }
      def constraints(tool)
        tool_schema(tool)&.pinned_arguments || {}
      end

      # The credential names `tool` runs with. `risk` overrides the tool's catalog risk for a
      # generic tool whose call is a read (a `request` GET runs with the read binding).
      sig { params(tool: String, risk: T.nilable(String)).returns(T::Array[String]) }
      def credentials_for(tool, risk: nil)
        schema = tool_schema(tool)
        return [] if schema.nil?

        spec&.credentials_for(risk || schema.risk) || []
      end

      # Refuses a call outside the run's plan: a tool the agent was not given, an argument
      # that differs from its pinned value, or one outside the agent's enum constraint.
      sig { params(tool: String, arguments: T::Hash[T.untyped, T.untyped]).void }
      def check!(tool, arguments)
        schema = tool_schema(tool)
        raise Refused, "run #{@run_id} may not call #{@server}.#{tool}" if schema.nil?

        args = stringify(arguments)
        schema.pinned_arguments.each do |name, pinned|
          next if args[name] == pinned

          raise Refused, "#{@server}.#{tool}: #{name} is pinned to #{pinned.to_json} for this agent"
        end
        (schema.input_schema["properties"] || {}).each do |name, property|
          next unless property.is_a?(Hash) && args.key?(name)

          allowed = property["enum"]
          raise Refused, "#{@server}.#{tool}: #{name} must be one of #{allowed.to_json}" unless
            allowed.nil? || allowed.include?(args[name])

          check_items!(tool, name, property["items"], args[name])
        end
      end

      # Whether `tool` runs with an approval-gated credential, so a call needs its token.
      sig { params(tool: String).returns(T::Boolean) }
      def gated?(tool)
        credentials_for(tool).any? { |name| @plan.credentials.find { |c| c.name == name }&.require_approval }
      end

      # Consumes this call's approval token (once per request: a second call here returns the
      # same consumption). Raises Refused when the call carries none, or it is unknown,
      # revoked, expired, bound to another call, tool or arguments, or already consumed by
      # another attempt.
      sig { params(tool: String, arguments: T::Hash[T.untyped, T.untyped]).returns(Registry::ApprovalTokens::Consumption) }
      def consume_approval!(tool, arguments)
        done = @consumption
        return done unless done.nil?

        token = @call.approval_token
        id = @call.id
        key = @call.idempotency_key
        raise Refused, "#{@server}.#{tool} needs this call's approval token; none was sent" if
          token.nil? || id.nil? || key.nil?

        @consumption = @store.approval_tokens.consume(
          token: token, run_id: @run_id, call_id: id, tool: tool, key: key, now: @clock.call.iso8601,
          args_digest: Registry::ApprovalTokens.args_digest(arguments, constraints(tool).keys)
        ) || raise(Refused, "#{@server}.#{tool}: the approval token is not valid for this call (unknown, " \
                            "expired, for another call, or already used)")
      end

      # Runs an approved call's effect at most once. For a gated tool, or any call that brings
      # an approval token, the token is consumed first; a retry of the same attempt gets the
      # result the first attempt recorded without running `block` again (one whose first
      # attempt failed before recording runs it again). Other calls just run `block`.
      sig do
        params(tool: String, arguments: T::Hash[T.untyped, T.untyped], block: T.proc.returns(String)).returns(String)
      end
      def once(tool, arguments, &block)
        return block.call unless gated?(tool) || !@call.approval_token.nil?

        consumption = consume_approval!(tool, arguments)
        recorded = consumption.result
        return recorded if consumption.status == Registry::ApprovalTokens::RETRY && !recorded.nil?

        result = block.call
        @store.approval_tokens.record_result(token: T.must(@call.approval_token), key: T.must(@call.idempotency_key),
                                             result: result)
        result
      end

      # The lease of the one credential `tool` runs with, leased at first use. A gated
      # credential needs this call's approval token (`consume_approval!`).
      sig do
        params(tool: String, arguments: T::Hash[T.untyped, T.untyped], risk: T.nilable(String)).returns(Lease)
      end
      def lease(tool, arguments = {}, risk: nil)
        leases = leases(tool, arguments, risk: risk)
        raise Refused, "#{@server}.#{tool} runs with #{leases.size} credentials; use #leases" unless leases.size == 1

        T.must(leases.first)
      end

      # Every credential `tool` runs with (`risk` as in credentials_for), leased at first use. A
      # read call's github credential is minted read-only (ServiceCredentials).
      sig do
        params(tool: String, arguments: T::Hash[T.untyped, T.untyped], risk: T.nilable(String))
          .returns(T::Array[Lease])
      end
      def leases(tool, arguments = {}, risk: nil)
        read = (risk || tool_schema(tool)&.risk) == Contracts::Risk::READ
        credentials_for(tool, risk: risk).map do |name|
          spec = @plan.credentials.find { |c| c.name == name }
          raise Refused, "credential #{name} is bound to #{@server} but not declared by the plan" if spec.nil?

          consume_approval!(tool, arguments) if spec.require_approval
          credentials = @credentials
          if credentials.nil?
            raise Refused,
                  "#{@server} cannot lease #{name}: the control plane has no Vault configured"
          end

          next credentials.lease(@run_id, spec) unless spec.engine == "github"

          credentials.lease(@run_id, spec, read_only: read)
        end
      end

      sig { returns(String) }
      def inspect
        "#<Fleet::MCP::RunContext run_id=#{@run_id} server=#{@server} call_id=#{@call.id}>"
      end
      alias to_s inspect

      private

      # An array argument's items against the agent's list constraint on them (the controller
      # puts a list constraint on an array parameter as its items' enum).
      sig { params(tool: String, name: String, items: T.untyped, value: T.untyped).void }
      def check_items!(tool, name, items, value)
        allowed = items.is_a?(Hash) ? items["enum"] : nil
        return if allowed.nil? || Array(value).all? { |item| allowed.include?(item) }

        raise Refused, "#{@server}.#{tool}: every #{name} must be one of #{allowed.to_json}"
      end

      # Arguments as JSON would carry them: string keys at every level.
      sig { params(arguments: T::Hash[T.untyped, T.untyped]).returns(T::Hash[String, T.untyped]) }
      def stringify(arguments)
        JSON.parse(JSON.generate(arguments))
      end
    end
  end
end
