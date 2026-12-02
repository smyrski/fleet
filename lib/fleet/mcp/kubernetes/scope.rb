# typed: strict
# frozen_string_literal: true

require "json"
require "sorbet-runtime"
require "fleet/kubernetes_clusters"
require "fleet/mcp/run_context"
require "fleet/mcp/service_credentials"
require "fleet/mcp/kubernetes/resources"
require "fleet/mcp/kubernetes/client"

module Fleet
  module MCP
    module Kubernetes
      # One tool call as the run's plan allows it (ADR-0011 §3): the call is checked against
      # the plan (allowed tool, pinned and enum arguments), its namespace must be one the
      # agent pinned, and its client runs with the credential the plan binds to the tool,
      # leased with the run's tool token, against that credential's cluster.
      class Scope
        extend T::Sig

        Connect = T.type_alias do
          T.proc.params(cluster: KubernetesClusters::Cluster, token: String).returns(Client)
        end

        # The annotation a write leaves on the object it changed, naming the run and tool call,
        # so a re-run of the same call (a crash between the effect and its recorded result)
        # finds its own change and does not act twice.
        MARKER = "fleet.dev/tool-call"

        sig { returns(String) }
        attr_reader :tool

        sig { returns(T::Hash[String, T.untyped]) }
        attr_reader :args

        sig { returns(RunContext) }
        attr_reader :context

        sig do
          params(context: RunContext, tool: String, args: T::Hash[T.untyped, T.untyped],
                 clusters: KubernetesClusters, connect: Connect).void
        end
        def initialize(context:, tool:, args:, clusters:, connect:)
          @context = context
          @tool = tool
          @args = T.let(JSON.parse(JSON.generate(args)), T::Hash[String, T.untyped])
          @clusters = clusters
          @connect = connect
          @lease = T.let(nil, T.nilable(Lease))
        end

        # Refuses a call outside the run's plan (RunContext#check!).
        sig { void }
        def check!
          @context.check!(@tool, @args)
        end

        # The namespaces the agent confined this tool to: its pinned namespace, or its enum;
        # nil when it may use any.
        sig { returns(T.nilable(T::Array[String])) }
        def namespaces
          schema = T.must(@context.tool_schema(@tool)) # check! refused a tool the plan lacks
          pinned = schema.pinned_arguments["namespace"]
          return Array(pinned).map(&:to_s) unless pinned.nil?

          allowed = schema.input_schema.dig("properties", "namespace", "enum")
          allowed.is_a?(Array) ? allowed.map(&:to_s) : nil
        end

        # The namespace a call on `resource` runs in: the one it names, the agent's only
        # allowed one, or the credential's. nil for a cluster-scoped resource or a listing
        # across namespaces (`all`), both refused when the agent confined its namespaces.
        sig { params(resource: Resource, all: T::Boolean).returns(T.nilable(String)) }
        def namespace(resource, all: false)
          allowed = namespaces
          unless resource.namespaced
            refuse!("#{resource.kind} is cluster-scoped", allowed) unless allowed.nil?
            return nil
          end
          if all
            refuse!("listing across namespaces", allowed) unless allowed.nil?
            return nil
          end
          in_namespace(allowed)
        end

        # The client for this call. `risk` overrides the tool's risk when choosing the binding
        # (a `request` read uses the read credential). The bound credential's cluster must be
        # the one the agent pinned, if it pinned one.
        sig { params(risk: T.nilable(String)).returns(Client) }
        def client(risk: nil)
          lease = @context.lease(@tool, @args, risk: risk)
          @lease = lease
          cluster = lease.fields["cluster"] || KubernetesClusters::DEFAULT
          pinned = @args["cluster"]
          if !pinned.nil? && pinned != cluster
            raise Error, "kubernetes.#{@tool}: the credential is for cluster #{cluster}, not #{pinned}"
          end

          @connect.call(@clusters.fetch(cluster), lease.value)
        rescue KubernetesClusters::Error => e
          raise Error, e.message
        end

        # A write's effect, at most once per approval (RunContext#once), with the write
        # binding's client.
        sig { params(block: T.proc.params(client: Client).returns(String)).returns(String) }
        def write(&block)
          @context.once(@tool, @args) { block.call(client) }
        end

        # The marker this call leaves on what it changes (MARKER); nil without a tool call id.
        sig { returns(T.nilable(String)) }
        def marker
          id = @context.call_id
          id.nil? ? nil : "#{@context.run_id}/#{id}"
        end

        # Whether the agent's plan holds this tool for a person's approval.
        sig { returns(T::Boolean) }
        def approved_tool?
          T.must(@context.tool_schema(@tool)).requires_approval
        end

        # The agent's pinned value of a constraint for this tool (`allow` for request).
        sig { params(name: String).returns(T.untyped) }
        def constraint(name)
          @context.constraints(@tool)[name]
        end

        # A resource by kind, or through API discovery for one the server does not know.
        sig { params(client: Client, kind: T.untyped, api_version: T.untyped).returns(Resource) }
        def resolve(client, kind, api_version)
          name = kind.to_s
          raise Error, "kind is required" if name.empty?

          known = Resources.known(name)
          version = api_version&.to_s
          return known if !known.nil? && (version.nil? || version == known.api_version)
          raise Error, "unknown kind #{name}; give its plural and api_version (group/version)" if version.nil?

          path = version.include?("/") ? "/apis/#{version}" : "/api/#{version}"
          Resources.discovered(version, name, client.get(path)) ||
            raise(Error, "#{version} has no resource #{name}")
        end

        private

        sig { params(what: String, allowed: T::Array[String]).void }
        def refuse!(what, allowed)
          raise RunContext::Refused,
                "kubernetes.#{@tool}: #{what} is outside this agent's namespaces (#{allowed.join(', ')})"
        end

        # check! already holds a named namespace to the agent's pin or enum; this also covers
        # the default it falls back to.
        sig { params(allowed: T.nilable(T::Array[String])).returns(String) }
        def in_namespace(allowed)
          namespace = @args["namespace"]&.to_s || default_namespace(allowed)
          if namespace.nil? || namespace.empty?
            raise Error, "kubernetes.#{@tool}: namespace is required#{" (one of #{allowed.join(', ')})" if allowed}"
          end

          refuse!("namespace #{namespace}", allowed) unless allowed.nil? || allowed.include?(namespace)
          namespace
        end

        # The agent's only namespace, or with no confinement the credential's.
        sig { params(allowed: T.nilable(T::Array[String])).returns(T.nilable(String)) }
        def default_namespace(allowed)
          return T.must(@lease).fields["namespace"] if allowed.nil? # client leased first

          allowed.size == 1 ? allowed.first : nil
        end
      end
    end
  end
end
