# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/mcp/kubernetes/resources"
require "fleet/mcp/kubernetes/shape"

module Fleet
  module MCP
    module Kubernetes
      # A list as kubectl-like rows: the columns that say whether each object is healthy,
      # per kind, and NAME and AGE for any other kind.
      module Columns
        extend T::Sig

        Obj = T.type_alias { T::Hash[String, T.untyped] }
        Row = T.type_alias { T.proc.params(object: Obj).returns(T::Array[T.untyped]) }

        COLUMNS = T.let({
          "pods" => [%w[READY STATUS RESTARTS],
                     ->(o) { [Columns.pod_ready(o), Columns.pod_status(o), Columns.restarts(o)] }],
          "deployments.apps" => [%w[READY UP-TO-DATE AVAILABLE],
                                 lambda { |o|
                                   s = o["status"] || {}
                                   ["#{s['readyReplicas'].to_i}/#{o.dig('spec', 'replicas').to_i}",
                                    s["updatedReplicas"].to_i, s["availableReplicas"].to_i]
                                 }],
          "statefulsets.apps" => [%w[READY],
                                  lambda { |o|
                                    ["#{o.dig('status', 'readyReplicas').to_i}/#{o.dig('spec', 'replicas').to_i}"]
                                  }],
          "daemonsets.apps" => [%w[DESIRED READY UP-TO-DATE AVAILABLE],
                                lambda { |o|
                                  s = o["status"] || {}
                                  [s["desiredNumberScheduled"].to_i, s["numberReady"].to_i,
                                   s["updatedNumberScheduled"].to_i, s["numberAvailable"].to_i]
                                }],
          "replicasets.apps" => [%w[DESIRED READY REVISION],
                                 lambda { |o|
                                   [o.dig("spec", "replicas").to_i, o.dig("status", "readyReplicas").to_i,
                                    o.dig("metadata", "annotations", "deployment.kubernetes.io/revision")]
                                 }],
          "services" => [%w[TYPE CLUSTER-IP PORTS],
                         lambda { |o|
                           ports = Array(o.dig("spec", "ports")).map { |p| "#{p['port']}/#{p['protocol'] || 'TCP'}" }
                           [o.dig("spec", "type"), o.dig("spec", "clusterIP"), ports.join(",")]
                         }],
          "nodes" => [%w[STATUS ROLES VERSION], ->(o) { Columns.node(o) }],
          "jobs.batch" => [%w[COMPLETIONS],
                           ->(o) { ["#{o.dig('status', 'succeeded').to_i}/#{o.dig('spec', 'completions') || 1}"] }],
          "secrets" => [%w[TYPE DATA], ->(o) { [o["type"], (o["data"] || {}).size] }],
          "configmaps" => [%w[DATA], ->(o) { [(o["data"] || {}).size + (o["binaryData"] || {}).size] }]
        }.freeze, T::Hash[String, [T::Array[String], Row]])

        # Rows for `items` of `resource`, with a NAMESPACE column for a listing across them.
        sig do
          params(resource: Resource, items: T::Array[Obj], now: Time, namespaces: T::Boolean).returns(String)
        end
        def self.render(resource, items, now, namespaces: false)
          return "No #{resource.plural} found." if items.empty?

          headers, row = COLUMNS[resource.canonical] || [[], ->(_o) { [] }]
          pods = resource.canonical == "pods"
          rows = items.map do |item|
            meta = item["metadata"] || {}
            cells = [meta["name"], *row.call(item), Shape.age(meta["creationTimestamp"], now)]
            cells << item.dig("spec", "nodeName") if pods
            namespaces ? [meta["namespace"], *cells] : cells
          end
          extra = pods ? ["NODE"] : []
          Shape.table([*(namespaces ? ["NAMESPACE"] : []), "NAME", *headers, "AGE", *extra], rows)
        end

        sig { params(pod: Obj).returns(String) }
        def self.pod_ready(pod)
          statuses = Array(pod.dig("status", "containerStatuses"))
          total = Array(pod.dig("spec", "containers")).size
          "#{statuses.count { |c| c['ready'] == true }}/#{[total, statuses.size].max}"
        end

        # What kubectl prints as STATUS: Terminating, a container's waiting or terminated
        # reason (CrashLoopBackOff, OOMKilled, ImagePullBackOff), or the phase.
        sig { params(pod: Obj).returns(String) }
        def self.pod_status(pod)
          return "Terminating" unless pod.dig("metadata", "deletionTimestamp").nil?

          reason = Array(pod.dig("status", "containerStatuses")).filter_map do |c|
            c.dig("state", "waiting", "reason") || c.dig("state", "terminated", "reason")
          end.first
          (reason || pod.dig("status", "reason") || pod.dig("status", "phase") || "Unknown").to_s
        end

        sig { params(pod: Obj).returns(Integer) }
        def self.restarts(pod)
          Array(pod.dig("status", "containerStatuses")).sum { |c| c["restartCount"].to_i }
        end

        sig { params(node: Obj).returns(T::Array[String]) }
        def self.node(node)
          ready = Array(node.dig("status", "conditions")).find { |c| c["type"] == "Ready" }
          status = ready && ready["status"] == "True" ? "Ready" : "NotReady"
          status += ",SchedulingDisabled" if node.dig("spec", "unschedulable") == true
          labels = node.dig("metadata", "labels") || {}
          prefix = "node-role.kubernetes.io/"
          roles = labels.keys.filter_map { |k| k.delete_prefix(prefix) if k.start_with?(prefix) }
          [status, roles.empty? ? "<none>" : roles.join(","), node.dig("status", "nodeInfo", "kubeletVersion").to_s]
        end
      end
    end
  end
end
