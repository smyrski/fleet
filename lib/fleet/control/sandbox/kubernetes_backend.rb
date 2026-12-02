# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/control/config"
require "fleet/control/sandbox/backend"
require "fleet/control/sandbox/kubectl"
require "fleet/control/sandbox/manifests"
require "fleet/appa_identity"

module Fleet
  module Control
    module Sandbox
      # Brings up one pod per run (design §9.1): per-run ServiceAccount, NetworkPolicy,
      # Secret with the run token, and the Pod with the sandbox worker plus the
      # appa-runtime sidecar. Everything goes through `Kubectl`.
      class KubernetesBackend < Backend
        extend T::Sig

        MODE = "kubernetes"
        WAIT_SLICE_SECONDS = 15
        # Every object `start` creates carries these labels (Manifests#labels).
        KINDS = "pods,secrets,networkpolicies,serviceaccounts"
        SELECTOR = "app.kubernetes.io/name=fleet-sandbox"
        RUN_LABEL = T.let("#{Manifests::LABEL_PREFIX}/run-id".freeze, String)

        # One object of a sandbox, as the reaper finds it in the namespace.
        class Recorded < T::Struct
          include Contracts::Serializable

          const :run_id, String
          const :kind, String # Pod, Secret, NetworkPolicy, ServiceAccount
          const :name, String
          const :created_at, T.nilable(String), default: nil
        end

        sig { params(config: Config, kubectl: T.nilable(Kubectl)).void }
        def initialize(config:, kubectl: nil)
          super()
          @config = config
          @kubectl = T.let(kubectl || Kubectl.new(binary: config.kubectl, context: config.kube_context,
                                                  namespace: config.kube_namespace), Kubectl)
        end

        sig { override.returns(String) }
        def mode
          MODE
        end

        sig { override.params(request: StartRequest, heartbeat: T.proc.void).returns(String) }
        def start(request, &heartbeat)
          manifests = Manifests.new(config: @config, input: request.input)
          secrets = request.secret_env
          objects = manifests.render(env: request.env, secret_keys: secrets.keys)
          objects.unshift(manifests.secret(secrets)) unless secrets.empty?
          @kubectl.apply(objects)
          wait_ready(manifests.pod_name, &heartbeat)
          "k8s:#{@kubectl.namespace}/#{manifests.pod_name}"
        end

        sig { override.params(run_id: String, sandbox_id: String).void }
        def stop(run_id:, sandbox_id:)
          pod = sandbox_id.split("/").last.to_s
          @kubectl.delete("pod", pod)
          @kubectl.delete("secret", "#{pod}-vault")
          @kubectl.delete("networkpolicy", "#{pod}-egress")
          @kubectl.delete("serviceaccount", pod.sub(/\Afleet-run-/, @config.service_account_prefix))
        end

        # The sandbox objects in the namespace, by their run label (design §8.7): what the
        # reaper reconciles against the registry, whether or not the index knows them.
        sig { returns(T::Array[Recorded]) }
        def recorded
          @kubectl.list(KINDS, SELECTOR).filter_map do |item|
            meta = item["metadata"] || {}
            run_id = (meta["labels"] || {})[RUN_LABEL]
            next unless run_id.is_a?(String)

            Recorded.new(run_id: run_id, kind: item["kind"].to_s, name: meta["name"].to_s,
                         created_at: meta["creationTimestamp"])
          end
        end

        # Deletes one object `recorded` listed; idempotent.
        sig { params(object: Recorded).void }
        def delete(object)
          @kubectl.delete(object.kind.downcase, object.name)
        end

        private

        # `kubectl wait` blocks, so it is called in slices with a heartbeat between them.
        sig { params(pod: String, heartbeat: T.proc.void).void }
        def wait_ready(pod, &heartbeat)
          remaining = @config.ready_timeout_seconds
          while remaining.positive?
            slice = [WAIT_SLICE_SECONDS, remaining].min
            return if @kubectl.ready?(pod, timeout_seconds: slice)

            phase = @kubectl.pod_phase(pod)
            raise Error, "sandbox pod #{pod} entered phase #{phase}" if %w[Failed Succeeded].include?(phase)

            heartbeat.call
            remaining -= slice
          end
          raise Error, "sandbox pod #{pod} not Ready after #{@config.ready_timeout_seconds}s"
        end
      end
    end
  end
end
