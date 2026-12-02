# typed: strict
# frozen_string_literal: true

require "yaml"
require "sorbet-runtime"
require "mcp"
require "fleet/version"
require "fleet/kubernetes_clusters"
require "fleet/mcp/run_context"
require "fleet/mcp/service_credentials"
require "fleet/mcp/kubernetes/client"
require "fleet/mcp/kubernetes/scope"
require "fleet/mcp/kubernetes/shape"
require "fleet/mcp/kubernetes/reads"
require "fleet/mcp/kubernetes/nodes"
require "fleet/mcp/kubernetes/rollouts"
require "fleet/mcp/kubernetes/writes"
require "fleet/mcp/kubernetes/drain"
require "fleet/mcp/kubernetes/request"

module Fleet
  module MCP
    module Kubernetes
      # The `kubernetes` platform tool service (ADR-0011 §2), mounted at /mcp/kubernetes. It
      # serves runs only: every call comes with the run's RunContext (Mounts), is checked
      # against the run's plan, and runs with the credential the plan binds to the tool,
      # leased here with the run's tool token, against that credential's cluster
      # (Fleet::KubernetesClusters). Tool names, descriptions and input schemas are the
      # catalog entry's (lib/fleet/controller/catalog/kubernetes.yaml), so the two cannot
      # drift; the schemas accept extra arguments because pinned ones are injected.
      class Server
        extend T::Sig

        CATALOG = T.let(File.expand_path("../../controller/catalog/kubernetes.yaml", __dir__), String)
        DEFAULT_MAX_BYTES = 65_536
        Clock = T.type_alias { T.proc.returns(Time) }

        sig do
          params(clusters: KubernetesClusters, max_bytes: Integer, connect: T.nilable(Scope::Connect),
                 clock: Clock, clock_ms: Drain::Clock, sleeper: Drain::Sleeper).void
        end
        def initialize(clusters:, max_bytes: DEFAULT_MAX_BYTES, connect: nil, clock: -> { Time.now.utc }, # rubocop:disable Metrics/ParameterLists
                       clock_ms: -> { Integer(Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond)) },
                       sleeper: ->(ms) { sleep(Rational(ms, 1000)) })
          @clusters = clusters
          @max_bytes = max_bytes
          @connect = T.let(connect || lambda { |cluster, token|
            Client.new(server: cluster.server, token: token, ca_file: cluster.ca_file, ca_data: cluster.ca_data)
          }, Scope::Connect)
          @clock = clock
          @clock_ms = clock_ms
          @sleeper = sleeper
        end

        # Builds the server from FLEET_K8S_CLUSTERS (or FLEET_K8S_SERVER / FLEET_K8S_CA_FILE)
        # and FLEET_K8S_MAX_BYTES; raises KubernetesClusters::Error without any cluster, so the
        # mount is skipped on a platform that reaches none.
        sig { params(env: T::Hash[String, String]).returns(Server) }
        def self.from_env(env)
          clusters = KubernetesClusters.from_env(env)
          raise KubernetesClusters::Error, "no Kubernetes cluster is configured (FLEET_K8S_CLUSTERS)" if clusters.empty?

          new(clusters: clusters, max_bytes: Integer(env.fetch("FLEET_K8S_MAX_BYTES", DEFAULT_MAX_BYTES.to_s)))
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
          ::MCP::Server.new(name: "kubernetes", version: Fleet::VERSION, tools: tools)
        end

        # One tool call: refused or failed calls answer as tool errors, never transport errors.
        sig { params(tool: String, server_context: T.untyped, args: T::Hash[T.untyped, T.untyped]).returns(::MCP::Tool::Response) }
        def respond(tool, server_context, args)
          context = RunContext.require!(server_context)
          scope = Scope.new(context: context, tool: tool, args: args, clusters: @clusters, connect: @connect)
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
          when "get", "describe", "events", "pod_status" then Reads.new(now: now).public_send(tool, scope)
          when "node_status", "top" then Nodes.new(now: now).public_send(tool, scope)
          when "rollout_status" then rollout_status(scope)
          when "drain" then Drain.new(clock_ms: @clock_ms, sleeper: @sleeper).call(scope)
          when "request" then Request.new.call(scope)
          else Writes.new(now: now).public_send(tool, scope)
          end
        end

        private

        sig { params(scope: Scope).returns(String) }
        def rollout_status(scope)
          resource, name = Rollouts.target(scope)
          client = scope.client
          rollouts = Rollouts.new(client, resource, T.must(scope.namespace(resource)))
          rollouts.status(rollouts.fetch(name))
        end
      end
    end
  end
end
