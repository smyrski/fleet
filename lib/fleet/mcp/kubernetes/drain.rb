# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/mcp/kubernetes/resources"
require "fleet/mcp/kubernetes/client"
require "fleet/mcp/kubernetes/shape"
require "fleet/mcp/kubernetes/scope"

module Fleet
  module MCP
    module Kubernetes
      # drain: cordon a node, then evict its pods through the Eviction API (policy/v1), which
      # refuses (429) an eviction a PodDisruptionBudget does not allow; those are retried until
      # the timeout. DaemonSet pods and mirror pods are left alone, as kubectl drain leaves
      # them. Pods no controller manages, and pods with emptyDir data, are refused before
      # anything changes unless the call says `force` / `delete_emptydir_data`. When the
      # agent's namespaces are pinned, a node with pods outside them is refused too.
      # Idempotent: cordoning a cordoned node and evicting a gone pod are no-ops.
      class Drain
        extend T::Sig

        Obj = T.type_alias { T::Hash[String, T.untyped] }
        Clock = T.type_alias { T.proc.returns(Integer) }
        Sleeper = T.type_alias { T.proc.params(ms: Integer).void }

        DEFAULT_TIMEOUT_SECONDS = 120
        RETRY_MS = 5_000
        POLL_MS = 1_000
        MIRROR = "kubernetes.io/config.mirror"

        sig { params(clock_ms: Clock, sleeper: Sleeper).void }
        def initialize(clock_ms:, sleeper:)
          @clock_ms = clock_ms
          @sleeper = sleeper
        end

        sig { params(scope: Scope).returns(String) }
        def call(scope)
          name = scope.args["name"].to_s
          timeout_ms = Integer(scope.args["timeout_seconds"] || DEFAULT_TIMEOUT_SECONDS) * 1000
          scope.write do |client|
            pods = node_pods(client, name)
            skipped, evict = plan(scope, name, pods)
            lines = [cordon(client, name)]
            lines << "skipped: #{skipped.join(', ')}" unless skipped.empty?
            lines.concat(evict_all(client, evict, timeout_ms))
            lines.join("\n")
          end
        end

        private

        sig { params(client: Client, name: String).returns(T::Array[Obj]) }
        def node_pods(client, name)
          Array(client.get(Resources.fetch("pods").path, { "fieldSelector" => "spec.nodeName=#{name}" })["items"])
        end

        # [what is skipped and why, the pods to evict]; raises for pods the call may not evict.
        sig { params(scope: Scope, name: String, pods: T::Array[Obj]).returns([T::Array[String], T::Array[Obj]]) }
        def plan(scope, name, pods)
          skipped = []
          evict = []
          blocked = []
          pods.each do |pod|
            reason = skip_reason(pod)
            next skipped << "#{label(pod)} (#{reason})" unless reason.nil?

            blocker = blocker(scope, pod)
            blocker.nil? ? evict << pod : blocked << "#{label(pod)} (#{blocker})"
          end
          raise Error, "cannot drain node/#{name}: #{blocked.join('; ')}" unless blocked.empty?

          [skipped, evict]
        end

        sig { params(pod: Obj).returns(T.nilable(String)) }
        def skip_reason(pod)
          return "mirror pod" if pod.dig("metadata", "annotations")&.key?(MIRROR)

          "DaemonSet" if Shape.controller(pod)&.fetch("kind", nil) == "DaemonSet"
        end

        sig { params(scope: Scope, pod: Obj).returns(T.nilable(String)) }
        def blocker(scope, pod)
          allowed = scope.namespaces
          namespace = pod.dig("metadata", "namespace").to_s
          return "namespace #{namespace} is outside this agent's namespaces" if allowed && !allowed.include?(namespace)
          return "no controller manages it; pass force to evict it" if Shape.controller(pod).nil? &&
                                                                       scope.args["force"] != true

          emptydir = Array(pod.dig("spec", "volumes")).any? { |v| v.key?("emptyDir") }
          "it has emptyDir data; pass delete_emptydir_data to evict it" if emptydir &&
                                                                           scope.args["delete_emptydir_data"] != true
        end

        sig { params(client: Client, name: String).returns(String) }
        def cordon(client, name)
          path = Resources.fetch("nodes").path(name: name)
          return "node/#{name} already cordoned" if client.get(path).dig("spec", "unschedulable") == true

          client.patch(path, { "spec" => { "unschedulable" => true } })
          "node/#{name} cordoned"
        end

        # Evicts every pod (retrying those a PodDisruptionBudget holds) and waits for them to
        # go, until the deadline; reports evicted pods and what is left.
        sig { params(client: Client, pods: T::Array[Obj], timeout_ms: Integer).returns(T::Array[String]) }
        def evict_all(client, pods, timeout_ms)
          deadline = @clock_ms.call + timeout_ms
          pending = pods.to_h { |p| [label(p), p] }
          held = T.let({}, T::Hash[String, String])
          evicted = T.let([], T::Array[String])
          terminating = T.let([], T::Array[String])
          loop do
            attempt(client, pending, evicted, held)
            terminating = evicted.reject { |key| gone?(client, key) }
            break if (pending.empty? && terminating.empty?) || @clock_ms.call >= deadline

            @sleeper.call(pending.empty? ? POLL_MS : RETRY_MS)
          end
          report(evicted, terminating, held, timeout_ms)
        end

        # One round of evictions: accepted ones move from `pending` to `evicted`; `held` keeps
        # why each pending pod was refused.
        sig do
          params(client: Client, pending: T::Hash[String, Obj], evicted: T::Array[String],
                 held: T::Hash[String, String]).void
        end
        def attempt(client, pending, evicted, held)
          pending.each do |key, pod|
            outcome = evict(client, pod)
            if outcome.nil?
              evicted << key
            else
              held[key] = outcome
            end
          end
          pending.reject! { |key, _| evicted.include?(key) }
          held.select! { |key, _| pending.key?(key) }
        end

        # nil when the eviction was accepted (or the pod is gone), the reason it was not otherwise.
        sig { params(client: Client, pod: Obj).returns(T.nilable(String)) }
        def evict(client, pod)
          meta = pod["metadata"] || {}
          path = Resources.fetch("pods").path(namespace: meta["namespace"], name: meta["name"], subresource: "eviction")
          client.post(path, { "apiVersion" => "policy/v1", "kind" => "Eviction",
                              "metadata" => { "name" => meta["name"], "namespace" => meta["namespace"] } })
          nil
        rescue ApiError => e
          return nil if e.status == 404
          return "a PodDisruptionBudget does not allow it yet" if e.status == 429

          e.message
        end

        sig { params(client: Client, key: String).returns(T::Boolean) }
        def gone?(client, key)
          namespace, name = key.split("/", 2)
          client.get(Resources.fetch("pods").path(namespace: namespace, name: name.to_s))
          false
        rescue ApiError => e
          raise unless e.status == 404

          true
        end

        sig do
          params(evicted: T::Array[String], terminating: T::Array[String], held: T::Hash[String, String],
                 timeout_ms: Integer).returns(T::Array[String])
        end
        def report(evicted, terminating, held, timeout_ms)
          lines = []
          lines << "evicted: #{evicted.join(', ')}" unless evicted.empty?
          lines << "still terminating after #{timeout_ms / 1000}s: #{terminating.join(', ')}" unless terminating.empty?
          unless held.empty?
            lines << ("not evicted after #{timeout_ms / 1000}s: " + held.map { |k, why| "#{k} (#{why})" }.join(", "))
          end
          lines << "drained: no pods to evict" if evicted.empty? && held.empty?
          lines
        end

        sig { params(pod: Obj).returns(String) }
        def label(pod)
          "#{pod.dig('metadata', 'namespace')}/#{pod.dig('metadata', 'name')}"
        end
      end
    end
  end
end
