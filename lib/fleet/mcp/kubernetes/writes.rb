# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/mcp/kubernetes/resources"
require "fleet/mcp/kubernetes/client"
require "fleet/mcp/kubernetes/shape"
require "fleet/mcp/kubernetes/rollouts"
require "fleet/mcp/kubernetes/scope"

module Fleet
  module MCP
    module Kubernetes
      # The write tools. Each runs inside Scope#write: at most once per approval, with the
      # write binding (an approval-gated credential is leased only for the approved call).
      # A crash between the effect and its recorded result makes the platform run the call
      # again, so each one is idempotent: scale sets an absolute count, cordon and uncordon
      # set a flag, rollout_restart and rollout_undo leave the call's marker on the workload
      # and recognise it, and delete_pod deletes only the pod (uid) it first found.
      class Writes
        extend T::Sig

        Obj = T.type_alias { T::Hash[String, T.untyped] }

        SCALABLE = T.let({ "deployment" => "deployments", "statefulset" => "statefulsets",
                           "replicaset" => "replicasets" }.freeze, T::Hash[String, String])
        RESTARTED_AT = "kubectl.kubernetes.io/restartedAt"
        # Deployment annotations rollout_undo keeps from the Deployment rather than the
        # ReplicaSet it returns to (kubectl's annotationsToSkip).
        UNDO_KEEP = %w[kubectl.kubernetes.io/last-applied-configuration deployment.kubernetes.io/revision
                       deployment.kubernetes.io/revision-history deployment.kubernetes.io/desired-replicas
                       deployment.kubernetes.io/max-replicas
                       deprecated.deployment.rollback.to].freeze

        sig { params(now: Time).void }
        def initialize(now:)
          @now = now
        end

        sig { params(scope: Scope).returns(String) }
        def scale(scope)
          kind = (scope.args["kind"] || "deployment").to_s
          resource = Resources.fetch(SCALABLE[kind] || raise(Error, "kind must be one of #{SCALABLE.keys.join(', ')}"))
          name = scope.args["name"].to_s
          replicas = Integer(scope.args["replicas"])
          scope.write do |client|
            path = resource.path(namespace: scope.namespace(resource), name: name, subresource: "scale")
            before = client.get(path).dig("spec", "replicas").to_i
            next "#{kind}/#{name} already has #{replicas} replicas" if before == replicas

            client.patch(path, { "spec" => { "replicas" => replicas } })
            "#{kind}/#{name} scaled from #{before} to #{replicas} replicas"
          end
        end

        sig { params(scope: Scope).returns(String) }
        def rollout_restart(scope)
          resource, name = Rollouts.target(scope)
          label = "#{resource.kind.downcase}/#{name}"
          scope.write do |client|
            path = resource.path(namespace: scope.namespace(resource), name: name)
            object = client.get(path)
            next "#{label} was already restarted by this call" if mine?(scope, object)
            raise Error, "#{label} is paused; resume it before restarting" if object.dig("spec", "paused") == true

            at = @now.utc.iso8601
            spec = { "template" => { "metadata" => { "annotations" => { RESTARTED_AT => at } } } }
            client.patch(path, { "metadata" => { "annotations" => marker(scope) }, "spec" => spec }, "strategic")
            "#{label} restarted (#{RESTARTED_AT}=#{at})"
          end
        end

        sig { params(scope: Scope).returns(String) }
        def rollout_undo(scope)
          resource, name = Rollouts.target(scope)
          label = "#{resource.kind.downcase}/#{name}"
          scope.write do |client|
            rollouts = Rollouts.new(client, resource, T.must(scope.namespace(resource)))
            object = rollouts.fetch(name)
            next "#{label} was already rolled back by this call" if mine?(scope, object)
            raise Error, "#{label} is paused; resume it before rolling back" if object.dig("spec", "paused") == true

            undo(scope, client, rollouts, object, label)
          end
        end

        sig { params(scope: Scope).returns(String) }
        def cordon(scope)
          schedulable(scope, false)
        end

        sig { params(scope: Scope).returns(String) }
        def uncordon(scope)
          schedulable(scope, true)
        end

        sig { params(scope: Scope).returns(String) }
        def delete_pod(scope)
          pods = Resources.fetch("pods")
          name = scope.args["name"].to_s
          wanted = scope.args["uid"]&.to_s
          scope.write do |client|
            path = pods.path(namespace: scope.namespace(pods), name: name)
            pod = begin
              client.get(path)
            rescue ApiError => e
              raise unless e.status == 404

              next "pod/#{name} not found; nothing to delete"
            end
            uid = pod.dig("metadata", "uid").to_s
            next "pod/#{name} was replaced (uid #{uid}, not #{wanted}); not deleted" if wanted && wanted != uid

            delete(client, path, name, uid, scope.args["grace_period_seconds"])
          end
        end

        private

        sig do
          params(client: Client, path: String, name: String, uid: String, grace: T.untyped).returns(String)
        end
        def delete(client, path, name, uid, grace)
          options = { "apiVersion" => "v1", "kind" => "DeleteOptions", "preconditions" => { "uid" => uid } }
          options["gracePeriodSeconds"] = Integer(grace) unless grace.nil?
          client.delete(path, options)
          "pod/#{name} deleted (uid #{uid})"
        rescue ApiError => e
          return "pod/#{name} is already gone" if e.status == 404
          return "pod/#{name} was replaced before the delete (uid #{uid} is gone); not deleted" if e.status == 409

          raise
        end

        sig { params(scope: Scope, schedulable: T::Boolean).returns(String) }
        def schedulable(scope, schedulable)
          path = Resources.fetch("nodes").path(name: scope.args["name"].to_s)
          verb = schedulable ? "uncordoned" : "cordoned"
          scope.write do |client|
            node = client.get(path)
            label = "node/#{node.dig('metadata', 'name')}"
            next "#{label} already #{verb}" if (node.dig("spec", "unschedulable") == true) != schedulable

            client.patch(path, { "spec" => { "unschedulable" => !schedulable } })
            "#{label} #{verb}"
          end
        end

        sig { params(scope: Scope, object: Obj).returns(T::Boolean) }
        def mine?(scope, object)
          marker = scope.marker
          !marker.nil? && object.dig("metadata", "annotations", Scope::MARKER) == marker
        end

        sig { params(scope: Scope).returns(T::Hash[String, String]) }
        def marker(scope)
          marker = scope.marker
          marker.nil? ? {} : { Scope::MARKER => marker }
        end

        sig do
          params(scope: Scope, client: Client, rollouts: Rollouts, object: Obj, label: String).returns(String)
        end
        def undo(scope, client, rollouts, object, label)
          revisions = rollouts.revisions(object)
          current = rollouts.current(object, revisions)
          target = target_revision(scope.args["to_revision"], revisions, current, label)
          template = target.template.except("$patch")
          if template == object.dig("spec", "template")
            return "#{label} skipped rollback: the current template already matches revision #{target.number}"
          end

          path = rollouts.path(object.dig("metadata", "name").to_s)
          if rollouts.deployment?
            client.patch(path, deployment_patch(scope, object, target), "json")
          else
            body = Shape.deep_copy(target.holder["data"] || {})
            body["metadata"] = { "annotations" => marker(scope) }
            client.patch(path, body, "strategic")
          end
          "#{label} rolled back to revision #{target.number} (#{Shape.images(target.template)})"
        end

        sig do
          params(wanted: T.untyped, revisions: T::Array[Rollouts::Revision], current: Integer, label: String)
            .returns(Rollouts::Revision)
        end
        def target_revision(wanted, revisions, current, label)
          on_record = revisions.map(&:number).join(", ")
          if wanted.nil? || wanted.to_i.zero?
            return revisions.select { |r| r.number < current }.last ||
                   raise(Error, "#{label} has no previous revision (on record: #{on_record})")
          end

          revisions.find { |r| r.number == wanted.to_i } ||
            raise(Error, "#{label} has no revision #{wanted} (on record: #{on_record})")
        end

        # kubectl's Deployment rollback: the ReplicaSet's template and annotations, guarded by
        # the Deployment's resourceVersion so a concurrent change fails the patch.
        sig { params(scope: Scope, object: Obj, target: Rollouts::Revision).returns(T::Array[Obj]) }
        def deployment_patch(scope, object, target)
          mine = object.dig("metadata", "annotations") || {}
          theirs = target.holder.dig("metadata", "annotations") || {}
          annotations = mine.slice(*UNDO_KEEP).merge(theirs.except(*UNDO_KEEP)).merge(marker(scope))
          version = object.dig("metadata", "resourceVersion")
          [{ "op" => "test", "path" => "/metadata/resourceVersion", "value" => version },
           { "op" => "replace", "path" => "/spec/template", "value" => target.template },
           { "op" => "add", "path" => "/metadata/annotations", "value" => annotations }]
        end
      end
    end
  end
end
