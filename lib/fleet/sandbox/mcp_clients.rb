# typed: strict
# frozen_string_literal: true

require "logger"
require "sorbet-runtime"
require "ruby_llm/mcp"
require "fleet/contracts"
require "fleet/telemetry/gen_ai"

module Fleet
  module Sandbox
    # Lazily opened ruby_llm-mcp clients, one per McpServerSpec (design §9.1). MCP is
    # HTTP-first: a spec with a `url` connects over streamable HTTP; a spec with only a
    # `command` falls back to stdio with the declared env.
    #
    # A platform tool service (`service`, ADR-0011) gets the run's mount bearer
    # (`mount_token`) and, on every call, the tool call's id in `X-Fleet-Tool-Call`; it
    # leases its credentials itself, so none is leased here. Its URL is the platform's mount
    # base (`platform_url`, FLEET_PLATFORM_MCP_URL) plus its name, when that is set.
    #
    # Any other catalog server's `inject` variable holds `{{ credential.<name> }}` in the plan;
    # at open time it is replaced with that bound credential's leased value
    # (`credential_value`) and passed as env (stdio) or as the Authorization bearer
    # (streamable). Nothing still holding `{{ ... }}` is ever sent.
    class McpClients
      extend T::Sig

      class Error < StandardError; end

      CALL_HEADER = "X-Fleet-Tool-Call"
      TOKEN_HEADER = "X-Fleet-Approval-Token"
      KEY_HEADER = "X-Fleet-Idempotency-Key"

      sig do
        params(servers: T::Array[Fleet::Contracts::McpServerSpec], base_env: T::Hash[String, String],
               credential_value: T.nilable(T.proc.params(name: String, var: String).returns(String)),
               mount_token: T.nilable(String), platform_url: T.nilable(String), logger: Logger,
               request_timeout_ms: Integer).void
      end
      def initialize(servers:, base_env: {}, credential_value: nil, mount_token: nil, platform_url: nil, # rubocop:disable Metrics/ParameterLists
                     logger: Logger.new($stderr), request_timeout_ms: 60_000)
        @specs = T.let(servers.to_h { |s| [s.name, s] }, T::Hash[String, Fleet::Contracts::McpServerSpec])
        @base_env = base_env
        @credential_value = credential_value
        @mount_token = mount_token
        @platform_url = platform_url
        @logger = logger
        @request_timeout_ms = request_timeout_ms
        @clients = T.let({}, T::Hash[String, RubyLLM::MCP::Client])
        @headers = T.let({}, T::Hash[String, T::Hash[String, String]])
      end

      sig { returns(T::Array[String]) }
      def names
        @specs.keys
      end

      sig { params(name: String).returns(RubyLLM::MCP::Client) }
      def client_for(name)
        @clients[name] ||= connect(spec_for(name))
      end

      # Calls `tool` on `server` and returns the text content (errors raised as Error). A
      # platform tool service also gets the call's identity: the model's tool call id, the
      # activity's idempotency key and, for an approved call, its single-use approval token.
      sig do
        params(server: String, tool: String, arguments: T::Hash[String, T.untyped], call_id: T.nilable(String),
               approval_token: T.nilable(String), idempotency_key: T.nilable(String)).returns(String)
      end
      def call(server, tool, arguments, call_id: nil, approval_token: nil, idempotency_key: nil) # rubocop:disable Metrics/ParameterLists
        Telemetry::GenAi.mcp_call(server, tool) do
          client = client_for(server)
          traced_headers(server, { CALL_HEADER => call_id, TOKEN_HEADER => approval_token,
                                   KEY_HEADER => idempotency_key })
          mcp_tool = client.tool(tool)
          raise Error, "server #{server} has no tool #{tool}" if mcp_tool.nil?

          text_of(mcp_tool.execute(**arguments.transform_keys(&:to_sym)))
        end
      end

      sig { void }
      def close
        @clients.each_value do |client|
          client.stop
        rescue StandardError => e
          @logger.warn("mcp client stop: #{e.class}: #{e.message}")
        end
        @clients.clear
      end

      private

      sig { params(name: String).returns(Fleet::Contracts::McpServerSpec) }
      def spec_for(name)
        @specs.fetch(name) { raise Error, "unknown MCP server #{name.inspect}" }
      end

      sig { params(spec: Fleet::Contracts::McpServerSpec).returns(RubyLLM::MCP::Client) }
      def connect(spec)
        return connect_service(spec) if spec.service

        injected = injected_env(spec)
        env = rendered_env(spec, injected)
        url = spec.url
        command = spec.command.first
        if url && !url.empty?
          @logger.info("mcp #{spec.name}: streamable #{url}")
          @headers[spec.name] = headers = Telemetry.inject(bearer_headers(spec, injected))
          connect_with(spec.name, :streamable, { url: url, headers: headers })
        elsif !command.nil?
          @logger.info("mcp #{spec.name}: stdio #{command}")
          connect_with(spec.name, :stdio, { command: command, args: T.must(spec.command[1..]), env: env })
        else
          raise Error, "MCP server #{spec.name} has neither url nor command"
        end
      end

      # A platform tool service: its mount, with the run's mount bearer and no credential.
      sig { params(spec: Fleet::Contracts::McpServerSpec).returns(RubyLLM::MCP::Client) }
      def connect_service(spec)
        token = @mount_token
        raise Error, "platform tool service #{spec.name} needs the run's mount token, and none is configured" if
          token.nil? || token.empty?

        base = @platform_url
        url = base.nil? || base.empty? ? spec.url.to_s : "#{base.chomp('/')}/#{spec.name}"
        @logger.info("mcp #{spec.name}: platform tool service #{url}")
        @headers[spec.name] = headers = Telemetry.inject({ "Authorization" => "Bearer #{token}" })
        connect_with(spec.name, :streamable, { url: url, headers: headers })
      end

      sig { params(name: String, transport: Symbol, config: T::Hash[Symbol, T.untyped]).returns(RubyLLM::MCP::Client) }
      def connect_with(name, transport, config)
        RubyLLM::MCP.client(name: name, transport_type: transport, request_timeout: @request_timeout_ms, config: config)
      end

      # The streamable transport sends the very hash it was given with every request, so
      # writing the current trace context into it before a call makes that call carry it
      # (W3C traceparent; design §17), and the call's identity with it for a platform tool
      # service (a header whose value is nil is dropped). Stdio servers get none.
      sig { params(server: String, identity: T::Hash[String, T.nilable(String)]).void }
      def traced_headers(server, identity)
        headers = @headers[server]
        return if headers.nil?

        Telemetry.inject(headers)
        return unless spec_for(server).service

        identity.each { |name, value| value.nil? ? headers.delete(name) : headers[name] = value }
      end

      # A streamable server receives its one injected credential as the bearer token.
      sig do
        params(spec: Fleet::Contracts::McpServerSpec, injected: T::Hash[String, String])
          .returns(T::Hash[String, String])
      end
      def bearer_headers(spec, injected)
        return {} if injected.empty?
        if injected.size > 1
          raise Error, "streamable MCP server #{spec.name} injects #{injected.size} credentials; it takes one bearer"
        end

        { "Authorization" => "Bearer #{injected.values.first}" }
      end

      # The server's env with its credentials filled in; refuses any `{{ ... }}` left over.
      sig do
        params(spec: Fleet::Contracts::McpServerSpec, injected: T::Hash[String, String])
          .returns(T::Hash[String, String])
      end
      def rendered_env(spec, injected)
        env = @base_env.merge(spec.env).merge(injected)
        templated = env.select { |_, value| Fleet::Contracts::CredentialRef.template?(value) }.keys
        raise Error, "MCP server #{spec.name}: unrendered template in #{templated.join(', ')}" unless templated.empty?

        env
      end

      # The spec's `{{ credential.<name> }}` variables, each replaced by the leased value of
      # a credential the spec names.
      sig { params(spec: Fleet::Contracts::McpServerSpec).returns(T::Hash[String, String]) }
      def injected_env(spec)
        spec.env.filter_map do |var, value|
          name = Fleet::Contracts::CredentialRef.name_in(value)
          next if name.nil?
          unless spec.credentials.include?(name)
            raise Error, "MCP server #{spec.name}: #{var} refers to credential #{name}, which it is not bound"
          end

          renderer = @credential_value
          raise Error, "MCP server #{spec.name} needs credential #{name} but no Vault is configured" if renderer.nil?

          [var, renderer.call(name, var)]
        end.to_h
      end

      sig { params(result: T.untyped).returns(String) }
      def text_of(result)
        case result
        when RubyLLM::MCP::Content then result.text.to_s
        when Hash
          raise Error, result[:error].to_s if result.key?(:error)

          result.to_json
        when nil then ""
        else result.to_s
        end
      end
    end
  end
end
