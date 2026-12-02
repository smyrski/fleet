# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/mcp/kubernetes/resources"
require "fleet/mcp/kubernetes/client"
require "fleet/mcp/kubernetes/shape"
require "fleet/mcp/kubernetes/columns"
require "fleet/mcp/kubernetes/quantity"
require "fleet/mcp/kubernetes/scope"

module Fleet
  module MCP
    module Kubernetes
      # Node health and resource usage: node_status (conditions, taints, allocatable against
      # requested) and top (metrics-server's current usage of pods or nodes).
      class Nodes
        extend T::Sig

        Obj = T.type_alias { T::Hash[String, T.untyped] }

        METRICS = "/apis/metrics.k8s.io/v1beta1"
        # Pods that hold node resources: everything not finished.
        ACTIVE = "status.phase!=Succeeded,status.phase!=Failed"

        sig { params(now: Time).void }
        def initialize(now:)
          @now = now
        end

        sig { params(scope: Scope).returns(String) }
        def node_status(scope)
          args = scope.args
          client = scope.client
          nodes = Resources.fetch("nodes")
          name = args["name"]&.to_s
          return detail(client, client.get(nodes.path(name: name))) unless name.nil?

          list = Array(client.get(nodes.path, { "labelSelector" => args["label_selector"] })["items"])
          return "No nodes found." if list.empty?

          "#{Columns.render(nodes, list, @now)}\n\n#{list.map { |n| summary(n) }.join("\n")}"
        end

        sig { params(scope: Scope).returns(String) }
        def top(scope)
          args = scope.args
          client = scope.client
          return top_nodes(client, args) if args["target"] == "nodes"

          namespace = scope.namespace(Resources.fetch("pods"), all: false)
          path = "#{METRICS}/namespaces/#{Resource.segment(T.must(namespace))}/pods"
          path += "/#{Resource.segment(args['name'].to_s)}" unless args["name"].nil?
          rows = metrics(client, path, args).map { |m| pod_usage(m) }
          rows.empty? ? "No pod metrics found." : Shape.table(%w[NAME CPU MEMORY], rows)
        end

        private

        sig { params(metrics: Obj).returns(T::Array[T.untyped]) }
        def pod_usage(metrics)
          containers = Array(metrics["containers"])
          cpu = containers.sum { |c| Quantity.millicores(c.dig("usage", "cpu") || "0") }
          memory = containers.sum { |c| Quantity.bytes(c.dig("usage", "memory") || "0") }
          [metrics.dig("metadata", "name"), "#{cpu}m", "#{Quantity.mebibytes(memory)}Mi"]
        end

        sig { params(client: Client, args: Obj).returns(String) }
        def top_nodes(client, args)
          path = "#{METRICS}/nodes"
          path += "/#{Resource.segment(args['name'].to_s)}" unless args["name"].nil?
          rows = metrics(client, path, args).map do |m|
            [m.dig("metadata", "name"), "#{Quantity.millicores(m.dig('usage', 'cpu') || '0')}m",
             "#{Quantity.mebibytes(Quantity.bytes(m.dig('usage', 'memory') || '0'))}Mi"]
          end
          rows.empty? ? "No node metrics found." : Shape.table(%w[NAME CPU MEMORY], rows)
        end

        # The metrics objects at `path` (one or a list); a clear error without metrics-server.
        sig { params(client: Client, path: String, args: Obj).returns(T::Array[Obj]) }
        def metrics(client, path, args)
          body = client.get(path, args["name"].nil? ? { "labelSelector" => args["label_selector"] } : {})
          body.key?("items") ? Array(body["items"]) : [body]
        rescue ApiError => e
          raise unless [404, 503].include?(e.status)

          raise Error, "metrics are not available: metrics-server (metrics.k8s.io) is not installed or not " \
                       "ready in this cluster (HTTP #{e.status})"
        end

        sig { params(node: Obj).returns(String) }
        def summary(node)
          pressure = pressures(node)
          taints = Array(node.dig("spec", "taints")).map { |t| taint(t) }
          "#{node.dig('metadata', 'name')}: #{pressure.empty? ? 'no pressure' : pressure.join(', ')}; " \
            "taints: #{taints.empty? ? 'none' : taints.join(', ')}"
        end

        sig { params(node: Obj).returns(T::Array[String]) }
        def pressures(node)
          Array(node.dig("status", "conditions")).filter_map do |c|
            "#{c['type']}=#{c['status']}" if c["type"] != "Ready" && c["status"] != "False"
          end
        end

        sig { params(taint: Obj).returns(String) }
        def taint(taint)
          "#{taint['key']}#{"=#{taint['value']}" if taint['value']}:#{taint['effect']}"
        end

        # One node: its row, conditions, taints, and allocatable against the requests of the
        # pods scheduled on it.
        sig { params(client: Client, node: Obj).returns(String) }
        def detail(client, node)
          name = node.dig("metadata", "name").to_s
          pods = Array(client.get(Resources.fetch("pods").path,
                                  { "fieldSelector" => "spec.nodeName=#{name},#{ACTIVE}" })["items"])
          lines = [Columns.render(Resources.fetch("nodes"), [node], @now), "", "Conditions:"]
          lines.concat(conditions(node))
          lines << "Allocated (requests of #{pods.size} pods):"
          lines.concat(allocation(node, pods))
          lines.join("\n")
        end

        sig { params(node: Obj).returns(T::Array[String]) }
        def conditions(node)
          lines = Array(node.dig("status", "conditions")).map do |c|
            "  #{c['type']}=#{c['status']} #{c['reason']}: #{Shape.message(c['message'])}".rstrip
          end
          taints = Array(node.dig("spec", "taints")).map { |t| taint(t) }
          lines + ["Taints: #{taints.empty? ? 'none' : taints.join(', ')}",
                   "Unschedulable: #{node.dig('spec', 'unschedulable') == true}"]
        end

        sig { params(node: Obj, pods: T::Array[Obj]).returns(T::Array[String]) }
        def allocation(node, pods)
          allocatable = node.dig("status", "allocatable") || {}
          containers = pods.flat_map { |p| Array(p.dig("spec", "containers")) }
          requests = containers.map { |c| c.dig("resources", "requests") || {} }
          cpu = requests.sum { |r| Quantity.millicores(r["cpu"] || "0") }
          memory = requests.sum { |r| Quantity.bytes(r["memory"] || "0") }
          cpu_total = Quantity.millicores(allocatable["cpu"] || "0")
          memory_total = Quantity.bytes(allocatable["memory"] || "0")
          ["  cpu: #{cpu}m of #{cpu_total}m allocatable (#{Quantity.percent(cpu, cpu_total)}%)",
           "  memory: #{Quantity.mebibytes(memory)}Mi of #{Quantity.mebibytes(memory_total)}Mi allocatable " \
           "(#{Quantity.percent(memory, memory_total)}%)",
           "  pods: #{pods.size} of #{allocatable['pods'] || '?'}"]
        end
      end
    end
  end
end
