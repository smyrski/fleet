# typed: strict
# frozen_string_literal: true

require "time"
require "sorbet-runtime"
require "fleet/contracts"
require "fleet/mcp/run_context"
require "fleet/mcp/aws/services"
require "fleet/mcp/aws/shape"
require "fleet/mcp/aws/scope"

module Fleet
  module MCP
    module Aws
      # The generic `call` tool (ADR-0011 §1): one operation of a service the agent
      # allowlists, as its pinned `allow` constraint (service => operations):
      #
      #   - ref: aws
      #     constraints:
      #       call: { allow: { ec2: [DescribeVolumes, "DescribeSnapshot*"], ecs: [UpdateService] } }
      #
      # Without an allowlist every call is refused. Operations are AWS API names (DescribeVolumes,
      # or describe_volumes); a trailing `*` matches read operations only, so a write is always
      # named exactly. Describe*, List* and Get* operations are reads: they run with the read
      # credential. Anything else is a write: it runs once per approval with the write
      # credential, and only while the plan holds `call` for approval. A write that takes an
      # idempotency token (EC2's ClientToken, ...) gets one derived from the run and tool call,
      # so AWS itself recognises a repeat. Parameters use the API's member names, in either
      # spelling (InstanceIds or instance_ids).
      #
      # Pins: every ARN in the parameters must be in the call's region and account, and start
      # with one of the agent's pinned ARN prefixes. With resource pins, a write must name its
      # target by ARN, and with pinned tags a write is refused (tags cannot be checked for an
      # arbitrary operation); reads are not filtered by tag.
      class Call
        extend T::Sig

        READ = /\A(Describe|List|Get)[A-Z]/

        # One operation as the call names it: the API name, the client method, the members
        # that take an idempotency token, the mapped parameters and the ARNs among them.
        class Request < T::Struct
          const :service, String
          const :name, String
          const :client_method, Symbol
          const :tokens, T::Array[Symbol]
          const :params, T::Hash[Symbol, T.untyped]
          const :arns, T::Array[String]

          extend T::Sig

          sig { returns(String) }
          def label
            "#{service}.#{name}"
          end

          sig { returns(T::Boolean) }
          def read?
            READ.match?(name)
          end
        end

        sig { params(scope: Scope).returns(String) }
        def call(scope)
          request = request(scope)
          check_arns!(scope, request.arns, request.read?)
          return perform(scope, scope.client(request.service, risk: Contracts::Risk::READ), request) if request.read?

          unless scope.approved_tool?
            raise RunContext::Refused, "aws.call: #{request.name} is a write and this agent excepts call from " \
                                       "approval, so it may only read"
          end
          scope.write(request.service) do |client|
            token = scope.idempotency_token(request.label)
            request.tokens.each { |member| request.params[member] ||= token } unless token.nil?
            perform(scope, client, request)
          end
        end

        private

        sig { params(scope: Scope).returns(Request) }
        def request(scope)
          args = scope.args
          service = args["service"].to_s
          unless Services::CALLABLE.include?(service)
            raise Error, "aws.call: service must be one of #{Services::CALLABLE.join(', ')}"
          end

          allow = allowlist(scope)
          name, method, input = operation(Services.client_class(service), args["operation"].to_s, service)
          permit!(allow, service, name, READ.match?(name))
          params = Params.convert(input, args["params"] || {}, name)
          Request.new(service: service, name: name, client_method: method, tokens: Params.token_members(input),
                      params: params,
                      arns: Params.arns(params))
        end

        sig { params(scope: Scope).returns(T::Hash[String, T::Array[String]]) }
        def allowlist(scope)
          raw = scope.constraint("allow")
          if !raw.is_a?(Hash) || raw.empty?
            raise RunContext::Refused, "aws.call is off for this agent: allowlist services and operations under " \
                                       "its constraints (call: { allow: { <service>: [Operation] } })"
          end

          raw.to_h { |service, ops| [service.to_s, Array(ops).map(&:to_s)] }
        end

        # The operation's API name, client method and input shape.
        sig { params(klass: T.untyped, wanted: String, service: String).returns([String, Symbol, T.untyped]) }
        def operation(klass, wanted, service)
          raise Error, "aws.call: operation is required" if wanted.empty?

          api = klass.api
          method = api.operation_names.find { |m| m.to_s == wanted || api.operation(m).name == wanted }
          raise Error, "aws.call: #{service} has no operation #{wanted}" if method.nil?

          op = api.operation(method)
          [op.name.to_s, method, op.input]
        end

        sig { params(allow: T::Hash[String, T::Array[String]], service: String, name: String, read: T::Boolean).void }
        def permit!(allow, service, name, read)
          granted = (allow[service] || []).any? do |pattern|
            pattern == name || (read && pattern.end_with?("*") && name.start_with?(pattern.delete_suffix("*")))
          end
          return if granted

          raise RunContext::Refused, "aws.call: #{service}.#{name} is not in this agent's allowlist " \
                                     "(#{allow.map { |s, ops| "#{s}: #{ops.join('/')}" }.join('; ')})"
        end

        # ARNs named in a call stay in its region and the pinned prefixes; with resource pins, a
        # write must name its target by ARN and may not rely on tags.
        sig { params(scope: Scope, arns: T::Array[String], read: T::Boolean).void }
        def check_arns!(scope, arns, read)
          pins = scope.pins
          prefixes = pins.arn_prefixes
          arns.each do |arn|
            next if prefixes.empty? || prefixes.any? { |p| arn.start_with?(p) }

            raise RunContext::Refused, "aws.call: #{arn} is outside this agent's resources (#{pins.describe})"
          end
          return if read || pins.empty?
          unless pins.tags.empty?
            raise RunContext::Refused, "aws.call: this agent pins resource tags, which call cannot check for a write"
          end
          return unless arns.empty?

          raise RunContext::Refused, "aws.call: this agent pins resources, so a write must name its target by ARN"
        end

        # The call, once its ARNs are known to be in the region and account it runs in.
        sig { params(scope: Scope, client: T.untyped, request: Request).returns(String) }
        def perform(scope, client, request)
          request.arns.each do |arn|
            _, _, _, region, account = arn.split(":", 6)
            if !region.to_s.empty? && region != scope.region
              raise RunContext::Refused, "aws.call: #{arn} is in region #{region}, not #{scope.region}"
            end
            if !account.to_s.empty? && account != scope.identity.account
              raise RunContext::Refused, "aws.call: #{arn} is in account #{account}, not #{scope.identity.account}"
            end
          end
          answer = Services.invoke(request.label) { client.public_send(request.client_method, request.params) }
          text = Shape.yaml(answer.data.to_h).strip
          ["", "{}"].include?(text) ? "#{request.label} succeeded (empty answer)" : text
        end
      end

      # Tool-call parameters mapped onto an operation's input shape, recursively: member names
      # in the API's spelling or the SDK's snake case, timestamps as ISO 8601 strings or Unix
      # seconds (as the other tools take them).
      module Params
        extend T::Sig

        sig { params(ref: T.untyped, value: T.untyped, operation: String).returns(T::Hash[Symbol, T.untyped]) }
        def self.convert(ref, value, operation)
          structure(ref.shape, value, operation)
        end

        sig { params(ref: T.untyped, value: T.untyped, path: String).returns(T.untyped) }
        def self.member(ref, value, path)
          shape = ref.shape
          case shape
          when ::Seahorse::Model::Shapes::StructureShape then structure(shape, value, path)
          when ::Seahorse::Model::Shapes::ListShape
            raise Error, "aws.call: #{path} must be a list" unless value.is_a?(Array)

            value.each_with_index.map { |v, i| member(shape.member, v, "#{path}[#{i}]") }
          when ::Seahorse::Model::Shapes::MapShape
            raise Error, "aws.call: #{path} must be an object" unless value.is_a?(Hash)

            value.to_h { |k, v| [k.to_s, member(shape.value, v, "#{path}.#{k}")] }
          when ::Seahorse::Model::Shapes::TimestampShape then timestamp(value, path)
          else value
          end
        end

        sig { params(shape: T.untyped, value: T.untyped, path: String).returns(T::Hash[Symbol, T.untyped]) }
        def self.structure(shape, value, path)
          raise Error, "aws.call: #{path} must be an object" unless value.is_a?(Hash)

          value.to_h do |key, v|
            name, ref = shape.members.find { |n, r| matches?(key.to_s, n, r) }
            if name.nil?
              known = shape.members.map { |_, r| r.location_name || "" }.reject(&:empty?)
              raise Error, "aws.call: #{path} has no member #{key} (members: #{known.join(', ')})"
            end
            [name, member(ref, v, "#{path}.#{key}")]
          end
        end

        sig { params(key: String, name: Symbol, ref: T.untyped).returns(T::Boolean) }
        def self.matches?(key, name, ref)
          plain = key.delete("_").downcase
          plain == name.to_s.delete("_") || plain == ref.location_name.to_s.downcase
        end

        sig { params(value: T.untyped, path: String).returns(Time) }
        def self.timestamp(value, path)
          case value
          when Integer then Time.at(value).utc
          when /\A\d+\z/ then Time.at(Integer(value, 10)).utc
          when String then Time.iso8601(value)
          else raise ArgumentError
          end
        rescue ArgumentError
          raise Error, "aws.call: #{path} must be an ISO 8601 time or Unix seconds"
        end

        # Every string in the parameters that is an ARN.
        sig { params(value: T.untyped).returns(T::Array[String]) }
        def self.arns(value)
          case value
          when Hash then value.values.flat_map { |v| arns(v) }
          when Array then value.flat_map { |v| arns(v) }
          when String then value.start_with?("arn:") ? [value] : []
          else []
          end
        end

        # The input members AWS treats as idempotency tokens (the SDK would fill them with a
        # random UUID).
        sig { params(ref: T.untyped).returns(T::Array[Symbol]) }
        def self.token_members(ref)
          ref.shape.members.select { |_, r| r["idempotencyToken"] }.map(&:first)
        end
      end
    end
  end
end
