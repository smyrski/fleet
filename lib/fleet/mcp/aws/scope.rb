# typed: strict
# frozen_string_literal: true

require "digest"
require "json"
require "sorbet-runtime"
require "fleet/contracts"
require "fleet/mcp/run_context"
require "fleet/mcp/service_credentials"
require "fleet/mcp/aws/services"

module Fleet
  module MCP
    module Aws
      # The resources an agent pinned (constraint `resources`): ARN prefixes and tags a
      # resource must carry. Empty when the agent pinned none.
      class Pins < T::Struct
        extend T::Sig

        const :arn_prefixes, T::Array[String], default: []
        const :tags, T::Hash[String, String], default: {}

        sig { params(raw: T.untyped).returns(Pins) }
        def self.from(raw)
          return new if raw.nil?
          raise Error, "the resources constraint must be an object with arn_prefixes and tags" unless raw.is_a?(Hash)

          tags = raw["tags"] || {}
          raise Error, "resources.tags must be an object of tag => value" unless tags.is_a?(Hash)

          new(arn_prefixes: Array(raw["arn_prefixes"]).map(&:to_s), tags: tags.to_h { |k, v| [k.to_s, v.to_s] })
        end

        sig { returns(T::Boolean) }
        def empty?
          arn_prefixes.empty? && tags.empty?
        end

        # Whether a resource with this ARN and these tags is inside the pins.
        sig { params(arn: T.nilable(String), tags: T::Hash[String, String]).returns(T::Boolean) }
        def allows?(arn, tags)
          arn_ok = arn_prefixes.empty? || (!arn.nil? && arn_prefixes.any? { |p| arn.start_with?(p) })
          arn_ok && self.tags.all? { |k, v| tags[k] == v }
        end

        sig { returns(String) }
        def describe
          parts = []
          parts << "ARN prefixes #{arn_prefixes.join(', ')}" unless arn_prefixes.empty?
          parts << "tags #{tags.map { |k, v| "#{k}=#{v}" }.join(', ')}" unless tags.empty?
          parts.join("; ")
        end
      end

      # Who the leased credential is (STS GetCallerIdentity), remembered per access key for the
      # process: the account every call runs in, checked against the agent's pin.
      class Identities
        extend T::Sig

        # The caller's account and ARN.
        class Identity < T::Struct
          const :account, String
          const :arn, String

          extend T::Sig

          # The partition from the caller's ARN (aws, aws-cn, aws-us-gov).
          sig { returns(String) }
          def partition
            arn.split(":")[1].to_s
          end
        end

        sig { void }
        def initialize
          @mutex = T.let(Mutex.new, Mutex)
          @known = T.let({}, T::Hash[String, Identity])
        end

        # The identity of `keys`, asking STS through `lookup` the first time.
        sig { params(keys: Services::Keys, lookup: T.proc.returns(Identity)).returns(Identity) }
        def fetch(keys, &lookup)
          id = Digest::SHA256.hexdigest(keys.access_key_id)
          known = @mutex.synchronize { @known[id] }
          return known unless known.nil?

          identity = lookup.call
          @mutex.synchronize { @known[id] = identity }
        end
      end

      # Platform configuration shared by every call: the regions the platform serves, endpoint
      # overrides by service, how clients are built, and the identity cache.
      class Config < T::Struct
        const :regions, T::Array[String]
        const :endpoints, T::Hash[String, String], default: {}
        const :connect, Services::Connect, default: Services::DEFAULT_CONNECT
        const :identities, Identities, factory: -> { Identities.new }
      end

      # One tool call as the run's plan allows it (ADR-0011 §3): checked against the plan
      # (allowed tool, pinned and enum arguments), run with the credential the plan binds to
      # the tool (leased with the run's tool token), in a region the agent, the platform and
      # the credential all allow, as an account the agent pinned.
      class Scope
        extend T::Sig

        sig { returns(String) }
        attr_reader :tool

        sig { returns(T::Hash[String, T.untyped]) }
        attr_reader :args

        sig { returns(RunContext) }
        attr_reader :context

        sig { params(context: RunContext, tool: String, args: T::Hash[T.untyped, T.untyped], config: Config).void }
        def initialize(context:, tool:, args:, config:)
          @context = context
          @tool = tool
          @args = T.let(JSON.parse(JSON.generate(args)), T::Hash[String, T.untyped])
          @config = config
          @region = T.let(nil, T.nilable(String))
          @identity = T.let(nil, T.nilable(Identities::Identity))
        end

        # Refuses a call outside the run's plan (RunContext#check!).
        sig { void }
        def check!
          @context.check!(@tool, @args)
        end

        # A client for `service` with the credential the tool runs with. `risk` overrides the
        # tool's risk when choosing the binding (a `call` read uses the read credential).
        # `endpoint_region` sends the call to another region than the one it is about (AWS
        # Health's one endpoint).
        sig do
          params(service: String, risk: T.nilable(String), endpoint_region: T.nilable(String)).returns(T.untyped)
        end
        def client(service, risk: nil, endpoint_region: nil)
          lease = @context.lease(@tool, @args, risk: risk)
          keys = keys(lease)
          region = resolve_region(lease)
          verify_account!(lease, keys, region)
          options = Services.options(region: endpoint_region || region, keys: keys,
                                     endpoint: @config.endpoints[service] || @config.endpoints["default"])
          @config.connect.call(service, options)
        end

        # A write's effect, at most once per approval (RunContext#once), with the write
        # binding's client for `service`.
        sig { params(service: String, block: T.proc.params(client: T.untyped).returns(String)).returns(String) }
        def write(service, &block)
          @context.once(@tool, @args) { block.call(client(service)) }
        end

        # The region the call runs in (after `client`).
        sig { returns(String) }
        def region
          T.must(@region)
        end

        # The account and ARN the call runs as (after `client`).
        sig { returns(Identities::Identity) }
        def identity
          T.must(@identity)
        end

        # The ARN of a resource in this call's region and account.
        sig { params(service: String, resource: String).returns(String) }
        def arn(service, resource)
          "arn:#{identity.partition}:#{service}:#{region}:#{identity.account}:#{resource}"
        end

        # The agent's pinned value of a constraint for this tool.
        sig { params(name: String).returns(T.untyped) }
        def constraint(name)
          @context.constraints(@tool)[name]
        end

        sig { returns(Pins) }
        def pins
          Pins.from(constraint("resources"))
        end

        # Refuses a resource outside the agent's pins.
        sig { params(what: String, arn: T.nilable(String), tags: T::Hash[String, String]).void }
        def permit_resource!(what, arn, tags)
          pins = self.pins
          return if pins.allows?(arn, tags)

          raise RunContext::Refused, "aws.#{@tool}: #{what} is outside this agent's resources (#{pins.describe})"
        end

        # Whether the agent's plan holds this tool for a person's approval.
        sig { returns(T::Boolean) }
        def approved_tool?
          T.must(@context.tool_schema(@tool)).requires_approval
        end

        # A client token for an operation that takes one, the same for every attempt of this
        # tool call, so AWS recognises a repeat. nil without a tool call id.
        sig { params(operation: String).returns(T.nilable(String)) }
        def idempotency_token(operation)
          id = @context.call_id
          return nil if id.nil?

          hex = Digest::SHA256.hexdigest("fleet/#{@context.run_id}/#{id}/#{operation}")
          "#{hex[0, 8]}-#{hex[8, 4]}-#{hex[12, 4]}-#{hex[16, 4]}-#{hex[20, 12]}"
        end

        # The values an agent confined a parameter to: its pinned value, or its enum; nil when
        # it may take any.
        sig { params(name: String).returns(T.nilable(T::Array[String])) }
        def allowed(name)
          schema = T.must(@context.tool_schema(@tool)) # check! refused a tool the plan lacks
          pinned = schema.pinned_arguments[name]
          return Array(pinned).map(&:to_s) unless pinned.nil?

          values = schema.input_schema.dig("properties", name, "enum")
          values.is_a?(Array) ? values.map(&:to_s) : nil
        end

        private

        sig { params(lease: Lease).returns(Services::Keys) }
        def keys(lease)
          fields = lease.fields
          Services::Keys.new(access_key_id: fields.fetch("access_key_id"),
                             secret_access_key: fields.fetch("secret_access_key"),
                             session_token: fields.fetch("session_token"))
        rescue KeyError
          raise Lease::Error, "aws credential #{lease.name} lease lacks STS keys"
        end

        # The call's region: the one it names, else the credential's, the agent's only one or
        # the platform's only one. It must be one the platform serves, the agent allows and
        # the credential (when it names one) is for.
        sig { params(lease: Lease).returns(String) }
        def resolve_region(lease)
          agent = allowed("region")
          credential = lease.fields["region"]
          region = @args["region"]&.to_s || credential || only(agent) || only(@config.regions)
          if region.nil?
            raise Error, "aws.#{@tool}: region is required (one of #{(agent || @config.regions).join(', ')})"
          end

          unless agent.nil? || agent.include?(region)
            refuse_region!(region, "is not one this agent may use (#{agent.join(', ')})")
          end
          refuse_region!(region, "is not served by this platform (#{@config.regions.join(', ')})") unless
            @config.regions.include?(region)
          refuse_region!(region, "differs from credential #{lease.name}'s region #{credential}") unless
            credential.nil? || credential == region
          @region = region
        end

        sig { params(region: String, why: String).void }
        def refuse_region!(region, why)
          raise RunContext::Refused, "aws.#{@tool}: region #{region} #{why}"
        end

        sig { params(values: T.nilable(T::Array[String])).returns(T.nilable(String)) }
        def only(values)
          values.nil? || values.size != 1 ? nil : values.first
        end

        # The credential's account (STS GetCallerIdentity, once per lease) must be one the agent
        # pinned, when it pinned any. STS is asked at its own endpoint override, else the
        # `default` one, like every other service.
        sig { params(lease: Lease, keys: Services::Keys, region: String).void }
        def verify_account!(lease, keys, region)
          identity = @config.identities.fetch(keys) do
            sts = @config.connect.call("sts", Services.options(region: region, keys: keys,
                                                               endpoint: @config.endpoints["sts"] ||
                                                                         @config.endpoints["default"]))
            answer = Services.invoke("sts.GetCallerIdentity") { sts.get_caller_identity }
            Identities::Identity.new(account: answer.account.to_s, arn: answer.arn.to_s)
          end
          @identity = identity
          named = @args["account"]&.to_s
          accounts = named.nil? ? allowed("account") : [named]
          return if accounts.nil? || accounts.include?(identity.account)

          raise RunContext::Refused, "aws.#{@tool}: credential #{lease.name} is for account #{identity.account}, " \
                                     "not this agent's (#{accounts.join(', ')})"
        end
      end
    end
  end
end
