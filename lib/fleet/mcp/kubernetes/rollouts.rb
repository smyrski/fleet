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
      # Revision history of Deployments (their ReplicaSets) and of StatefulSets and DaemonSets
      # (their ControllerRevisions), as kubectl reads it: what rollout_status shows and
      # rollout_undo returns to.
      class Rollouts
        extend T::Sig

        Obj = T.type_alias { T::Hash[String, T.untyped] }

        KINDS = T.let({ "deployment" => "deployments", "statefulset" => "statefulsets",
                        "daemonset" => "daemonsets" }.freeze, T::Hash[String, String])
        REVISION = "deployment.kubernetes.io/revision"
        CHANGE_CAUSE = "kubernetes.io/change-cause"

        # One revision on record: its number, the object holding it and its pod template.
        class Revision < T::Struct
          const :number, Integer
          const :name, String
          const :template, T::Hash[String, T.untyped]
          const :holder, T::Hash[String, T.untyped]
        end

        sig { params(scope: Scope).returns([Resource, String]) }
        def self.target(scope)
          kind = (scope.args["kind"] || "deployment").to_s
          plural = KINDS[kind] || raise(Error, "kind must be one of #{KINDS.keys.join(', ')}")
          [Resources.fetch(plural), scope.args["name"].to_s]
        end

        sig { params(client: Client, resource: Resource, namespace: String).void }
        def initialize(client, resource, namespace)
          @client = client
          @resource = resource
          @namespace = namespace
        end

        sig { params(name: String).returns(String) }
        def path(name)
          @resource.path(namespace: @namespace, name: name)
        end

        sig { params(name: String).returns(Obj) }
        def fetch(name)
          @client.get(path(name))
        end

        sig { returns(T::Boolean) }
        def deployment?
          @resource.plural == "deployments"
        end

        # The workload's revisions, oldest first.
        sig { params(object: Obj).returns(T::Array[Revision]) }
        def revisions(object)
          selector = Shape.selector(object.dig("spec", "selector"))
          uid = object.dig("metadata", "uid")
          if @resource.plural == "deployments"
            holders = list("replicasets", selector).select { |rs| Shape.owned_by?(rs, uid) }
            found = holders.map do |rs|
              Revision.new(number: rs.dig("metadata", "annotations", REVISION).to_i, name: rs.dig("metadata", "name"),
                           template: without_hash(rs.dig("spec", "template") || {}), holder: rs)
            end
          else
            holders = list("controllerrevisions", selector).select { |cr| Shape.owned_by?(cr, uid) }
            found = holders.map do |cr|
              Revision.new(number: cr["revision"].to_i, name: cr.dig("metadata", "name"),
                           template: cr.dig("data", "spec", "template") || {}, holder: cr)
            end
          end
          found.sort_by(&:number)
        end

        # The workload's current revision number.
        sig { params(object: Obj, revisions: T::Array[Revision]).returns(Integer) }
        def current(object, revisions)
          if @resource.plural == "deployments"
            object.dig("metadata", "annotations", REVISION).to_i
          elsif @resource.plural == "statefulsets"
            revisions.find do |r|
              r.name == object.dig("status", "updateRevision")
            end&.number || revisions.last&.number.to_i
          else
            revisions.last&.number.to_i
          end
        end

        sig { params(object: Obj).returns(String) }
        def status(object)
          revisions = revisions(object)
          now = current(object, revisions)
          rows = revisions.map do |r|
            cause = r.holder.dig("metadata", "annotations", CHANGE_CAUSE) || ""
            ["#{r.number}#{' *' if r.number == now}", r.name, Shape.images(r.template), Shape.message(cause)]
          end
          lines = [progress(object), replicas(object), *conditions(object), "current revision: #{now}"]
          table = rows.empty? ? "<none>" : Shape.table(%w[REVISION HOLDER IMAGES CHANGE-CAUSE], rows)
          "#{lines.join("\n")}\n\nRevisions (* current):\n#{table}"
        end

        private

        sig { params(plural: String, selector: String).returns(T::Array[Obj]) }
        def list(plural, selector)
          Array(@client.get(Resources.fetch(plural).path(namespace: @namespace),
                            { "labelSelector" => selector })["items"]).grep(Hash)
        end

        # A ReplicaSet's pod template without the pod-template-hash label the controller adds.
        sig { params(template: Obj).returns(Obj) }
        def without_hash(template)
          copy = Shape.deep_copy(template)
          labels = copy.dig("metadata", "labels")
          labels.delete("pod-template-hash") if labels.is_a?(Hash)
          copy
        end

        # The one-line verdict kubectl rollout status prints.
        sig { params(object: Obj).returns(String) }
        def progress(object)
          name = "#{@resource.kind.downcase}/#{object.dig('metadata', 'name')}"
          if object.dig("metadata", "generation").to_i > object.dig("status", "observedGeneration").to_i
            return "#{name}: waiting for the spec update to be observed"
          end

          case @resource.plural
          when "deployments" then deployment_progress(name, object)
          when "statefulsets" then statefulset_progress(name, object)
          else daemonset_progress(name, object)
          end
        end

        sig { params(name: String, object: Obj).returns(String) }
        def deployment_progress(name, object)
          spec = object.dig("spec", "replicas").to_i
          status = object["status"] || {}
          updated = status["updatedReplicas"].to_i
          deadline = Array(status["conditions"]).any? { |c| c["reason"] == "ProgressDeadlineExceeded" }
          return "#{name}: exceeded its progress deadline" if deadline
          return "#{name}: waiting, #{updated} of #{spec} new replicas updated" if updated < spec
          if status["replicas"].to_i > updated
            return "#{name}: waiting, #{status['replicas'].to_i - updated} old replicas pending termination"
          end
          if status["availableReplicas"].to_i < updated
            return "#{name}: waiting, #{status['availableReplicas'].to_i} of #{updated} updated replicas available"
          end

          "#{name}: successfully rolled out"
        end

        sig { params(name: String, object: Obj).returns(String) }
        def statefulset_progress(name, object)
          status = object["status"] || {}
          spec = object.dig("spec", "replicas").to_i
          if status["readyReplicas"].to_i < spec
            return "#{name}: waiting, #{status['readyReplicas'].to_i} of #{spec} pods ready"
          end
          if status["updateRevision"] != status["currentRevision"]
            return "#{name}: waiting, #{status['updatedReplicas'].to_i} of #{spec} pods at revision " \
                   "#{status['updateRevision']}"
          end

          "#{name}: rolling update complete, #{spec} pods at revision #{status['currentRevision']}"
        end

        sig { params(name: String, object: Obj).returns(String) }
        def daemonset_progress(name, object)
          status = object["status"] || {}
          desired = status["desiredNumberScheduled"].to_i
          if status["updatedNumberScheduled"].to_i < desired
            return "#{name}: waiting, #{status['updatedNumberScheduled'].to_i} of #{desired} pods updated"
          end
          if status["numberAvailable"].to_i < desired
            return "#{name}: waiting, #{status['numberAvailable'].to_i} of #{desired} updated pods available"
          end

          "#{name}: successfully rolled out"
        end

        sig { params(object: Obj).returns(String) }
        def replicas(object)
          status = object["status"] || {}
          keys = %w[replicas updatedReplicas readyReplicas availableReplicas unavailableReplicas
                    desiredNumberScheduled updatedNumberScheduled numberReady numberAvailable]
          counts = keys.filter_map { |k| "#{k}=#{status[k]}" if status.key?(k) }
          "spec.replicas=#{object.dig('spec', 'replicas') || '-'} #{counts.join(' ')}".rstrip
        end

        sig { params(object: Obj).returns(T::Array[String]) }
        def conditions(object)
          Array(object.dig("status", "conditions")).map do |c|
            "condition #{c['type']}=#{c['status']} #{c['reason']}: #{Shape.message(c['message'])}".rstrip
          end
        end
      end
    end
  end
end
