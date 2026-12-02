# typed: strict
# frozen_string_literal: true

require "json"
require "yaml"
require "sorbet-runtime"
require "mcp"
require "fleet/version"
require "fleet/credential_rules"
require "fleet/mcp/run_context"
require "fleet/mcp/service_credentials"
require "fleet/mcp/aws/services"
require "fleet/mcp/aws/shape"
require "fleet/mcp/aws/scope"
require "fleet/mcp/aws/cloudwatch"
require "fleet/mcp/aws/reads"
require "fleet/mcp/aws/describe"
require "fleet/mcp/aws/writes"
require "fleet/mcp/aws/call"

module Fleet
  module MCP
    module Aws
      # The `aws` platform tool service (ADR-0011 §2), mounted at /mcp/aws. It serves runs
      # only: every call comes with the run's RunContext (Mounts), is checked against the run's
      # plan, and runs with the STS credentials the plan binds to the tool, leased here from
      # Vault's AWS engine with the run's tool token. Tool names, descriptions and input
      # schemas are the catalog entry's (lib/fleet/controller/catalog/aws.yaml); the schemas
      # accept extra arguments because pinned ones are injected.
      #
      # Configuration: FLEET_AWS_REGIONS (required; the regions the platform calls, comma
      # separated), FLEET_AWS_ENDPOINTS (optional JSON, service => endpoint URL, `default` for
      # every service: VPC endpoints, or a fake AWS in tests), FLEET_AWS_MAX_BYTES.
      class Server
        extend T::Sig

        CATALOG = T.let(File.expand_path("../../controller/catalog/aws.yaml", __dir__), String)
        DEFAULT_MAX_BYTES = 32_768
        Clock = T.type_alias { T.proc.returns(Time) }

        sig { params(config: Config, max_bytes: Integer, clock: Clock).void }
        def initialize(config:, max_bytes: DEFAULT_MAX_BYTES, clock: -> { Time.now.utc })
          @config = config
          @max_bytes = max_bytes
          @clock = clock
        end

        # Builds the server from the environment; raises Error without FLEET_AWS_REGIONS, so the
        # mount is skipped on a platform that calls no AWS region.
        sig { params(env: T::Hash[String, String]).returns(Server) }
        def self.from_env(env)
          regions = env["FLEET_AWS_REGIONS"].to_s.split(",").map(&:strip).reject(&:empty?)
          raise Error, "no AWS region is configured (FLEET_AWS_REGIONS)" if regions.empty?

          bad = regions.grep_v(CredentialRules::AWS_REGION)
          raise Error, "FLEET_AWS_REGIONS: #{bad.join(', ')} is not an AWS region" unless bad.empty?

          new(config: Config.new(regions: regions, endpoints: endpoints(env["FLEET_AWS_ENDPOINTS"])),
              max_bytes: Integer(env.fetch("FLEET_AWS_MAX_BYTES", DEFAULT_MAX_BYTES.to_s)))
        end

        sig { params(raw: T.nilable(String)).returns(T::Hash[String, String]) }
        def self.endpoints(raw)
          return {} if raw.nil? || raw.strip.empty?

          parsed = JSON.parse(raw)
          raise Error, "FLEET_AWS_ENDPOINTS must be a JSON object of service => URL" unless
            parsed.is_a?(Hash) && parsed.values.all?(String)

          unknown = parsed.keys - Services::TABLE.keys - ["default"]
          raise Error, "FLEET_AWS_ENDPOINTS: unknown service #{unknown.join(', ')}" unless unknown.empty?

          parsed
        rescue JSON::ParserError
          raise Error, "FLEET_AWS_ENDPOINTS must be a JSON object of service => URL"
        end

        # The catalog entry's tools: name => [description, input schema].
        sig { returns(T::Hash[String, [String, T::Hash[String, T.untyped]]]) }
        def self.catalog_tools
          spec = YAML.safe_load_file(CATALOG, aliases: false).fetch("spec")
          spec.fetch("tools").to_h do |name, tool|
            schema = tool.fetch("input_schema").except("additionalProperties")
            [name, [tool.fetch("description").to_s.strip, schema]]
          end
        end

        sig { returns(::MCP::Server) }
        def build
          server = self
          tools = Server.catalog_tools.map do |name, (description, schema)|
            ::MCP::Tool.define(name: name, description: description,
                               input_schema: schema) do |server_context: nil, **args|
              server.respond(name, server_context, args)
            end
          end
          ::MCP::Server.new(name: "aws", version: Fleet::VERSION, tools: tools)
        end

        # One tool call: refused or failed calls answer as tool errors, never transport errors.
        sig { params(tool: String, server_context: T.untyped, args: T::Hash[T.untyped, T.untyped]).returns(::MCP::Tool::Response) }
        def respond(tool, server_context, args)
          context = RunContext.require!(server_context)
          scope = Scope.new(context: context, tool: tool, args: args, config: @config)
          scope.check!
          text = Shape.cap(dispatch(tool, scope), @max_bytes)
          ::MCP::Tool::Response.new([{ type: "text", text: text }])
        rescue Error, RunContext::Refused, Lease::Error, ArgumentError, TypeError => e
          ::MCP::Tool::Response.new([{ type: "text", text: e.message }], error: true)
        end

        sig { params(tool: String, scope: Scope).returns(String) }
        def dispatch(tool, scope)
          now = @clock.call
          case tool
          when "describe" then Describe.new.call(scope)
          when "set_desired_capacity" then Writes.new.desired_capacity(scope)
          when "call" then Call.new.call(scope)
          when "cloudwatch_metrics", "cloudwatch_alarms" then CloudWatch.new(now: now).public_send(tool, scope)
          else Reads.new(now: now).public_send(tool, scope)
          end
        end
      end
    end
  end
end
