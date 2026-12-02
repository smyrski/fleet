# typed: strict
# frozen_string_literal: true

require "ipaddr"
require "sorbet-runtime"
require "fleet/appa_identity"
require "fleet/contracts"
require "fleet/control/config"
require "fleet/control/sandbox/backend"
require "fleet/control/sandbox/environment"

module Fleet
  module Control
    module Sandbox
      # Renders the Kubernetes objects for one run's sandbox (design §9.1) as plain hashes:
      # a per-run ServiceAccount, a NetworkPolicy from `sandbox.egress`, the Pod, and
      # separately the Secret that carries the Vault and OpenAPPA tokens. Pure: no I/O, so the shape is
      # unit-tested directly.
      class Manifests
        extend T::Sig

        APPA_PORT = 18_787
        APPA_STATE_DIR = "/var/lib/appa"
        # The node's instance metadata service (EC2 IPv4 and IPv6), which serves the node
        # role's credentials: no sandbox egress rule may reach it.
        METADATA_CIDRS = %w[169.254.169.254/32 fd00:ec2::254/128].freeze
        LABEL_PREFIX = "fleet.dev"

        sig { params(config: Config, input: Contracts::SandboxStartInput).void }
        def initialize(config:, input:)
          @config = config
          @input = input
          @plan = T.let(input.plan, Contracts::RunPlan)
        end

        sig { returns(String) }
        def pod_name
          "fleet-run-#{sanitized_run_id}"
        end

        sig { returns(String) }
        def service_account_name
          "#{@config.service_account_prefix}#{sanitized_run_id}"
        end

        sig { returns(String) }
        def network_policy_name
          "#{pod_name}-egress"
        end

        sig { returns(String) }
        def secret_name
          "#{pod_name}-vault"
        end

        sig { returns(T::Hash[String, String]) }
        def labels
          { "app.kubernetes.io/name" => "fleet-sandbox",
            "app.kubernetes.io/managed-by" => "fleet-control",
            "#{LABEL_PREFIX}/run-id" => @input.run_id,
            "#{LABEL_PREFIX}/team" => @plan.agent.team,
            "#{LABEL_PREFIX}/agent" => @plan.agent.name }
        end

        # Everything except the Secret, in apply order. Safe to log and to return from an
        # activity for inspection.
        # `secret_keys` are the variables the per-run Secret holds (Environment.secrets).
        sig do
          params(env: T::Hash[String, String], secret_keys: T::Array[String])
            .returns(T::Array[T::Hash[String, T.untyped]])
        end
        def render(env:, secret_keys: [])
          [service_account, network_policy, pod(env: env, secret_keys: secret_keys)]
        end

        # The per-run Secret: the Vault run token, the run's mount bearer and the run's
        # OpenAPPA authority token, keyed by the variable each container reads. Rendered only
        # to be applied; never returned or logged.
        sig { params(values: T::Hash[String, String]).returns(T::Hash[String, T.untyped]) }
        def secret(values)
          { "apiVersion" => "v1", "kind" => "Secret", "metadata" => metadata(secret_name),
            "type" => "Opaque", "stringData" => values }
        end

        sig { returns(T::Hash[String, T.untyped]) }
        def service_account
          { "apiVersion" => "v1", "kind" => "ServiceAccount", "metadata" => metadata(service_account_name),
            "automountServiceAccountToken" => true }
        end

        # Egress allowlist from `sandbox.egress` plus the platform endpoints every sandbox
        # needs (Temporal frontend, Vault). Entries are `host:port` or `cidr:port`;
        # Kubernetes NetworkPolicy cannot match hostnames, so a hostname entry opens its port
        # to any destination and the host list is kept in an annotation for the audit trail
        # and for an egress proxy to enforce. DNS to the cluster resolver is always allowed.
        # No rule reaches the instance metadata service (METADATA_CIDRS): "any destination"
        # is 0.0.0.0/0 and ::/0 with it excepted, a CIDR that contains it excepts it, and a
        # CIDR that is it is refused.
        sig { returns(T::Hash[String, T.untyped]) }
        def network_policy
          entries = (@plan.sandbox.egress + @config.platform_egress).map { |e| parse_egress(e) }
          meta = metadata(network_policy_name)
          hosts = entries.map { |e| "#{e[:host]}:#{e[:port]}" }.join(",")
          meta["annotations"] = { "#{LABEL_PREFIX}/egress-hosts" => hosts }
          { "apiVersion" => "networking.k8s.io/v1", "kind" => "NetworkPolicy", "metadata" => meta,
            "spec" => { "podSelector" => { "matchLabels" => { "#{LABEL_PREFIX}/run-id" => @input.run_id } },
                        "policyTypes" => %w[Ingress Egress],
                        "ingress" => [],
                        "egress" => [dns_rule] + entries.map { |e| egress_rule(e) } } }
        end

        sig { params(env: T::Hash[String, String], secret_keys: T::Array[String]).returns(T::Hash[String, T.untyped]) }
        def pod(env:, secret_keys: [])
          spec = {
            "restartPolicy" => "Never",
            "serviceAccountName" => service_account_name,
            "automountServiceAccountToken" => true,
            "securityContext" => { "runAsNonRoot" => true, "runAsUser" => 1000, "runAsGroup" => 1000,
                                   "fsGroup" => 1000, "seccompProfile" => { "type" => "RuntimeDefault" } },
            "initContainers" => [fetch_bundle_container],
            "containers" => [sandbox_container(env, secret_keys), appa_container],
            "volumes" => [{ "name" => "bundle", "emptyDir" => {} },
                          { "name" => "appa-state", "emptyDir" => { "medium" => "Memory", "sizeLimit" => "64Mi" } },
                          { "name" => "scratch",
                            "emptyDir" => { "medium" => @config.scratch_medium,
                                            "sizeLimit" => "#{@plan.sandbox.scratch_bytes / (1024 * 1024)}Mi" } }]
          }
          runtime_class = runtime_class_name
          spec["runtimeClassName"] = runtime_class if runtime_class
          { "apiVersion" => "v1", "kind" => "Pod", "metadata" => metadata(pod_name), "spec" => spec }
        end

        # `strong` maps to the cluster's configured class or is refused; `standard` runs on the
        # cluster default with the hardened securityContext (design §9.1).
        sig { returns(T.nilable(String)) }
        def runtime_class_name
          case @plan.sandbox.isolation
          when "strong"
            name = @config.strong_runtime_class
            if name.nil?
              raise Error, "agent #{@plan.agent} requires strong isolation but this cluster has no strong " \
                           "RuntimeClass configured (deploy/platform/values.yaml sandbox.runtimeClasses.strong)"
            end
            name
          when "standard"
            nil
          else
            raise Error, "unknown sandbox isolation #{@plan.sandbox.isolation.inspect}"
          end
        end

        private

        sig { returns(String) }
        def sanitized_run_id
          @input.run_id.downcase.gsub(/[^a-z0-9-]/, "-").gsub(/\A-+|-+\z/, "")[0, 48].to_s
        end

        sig { params(name: String).returns(T::Hash[String, T.untyped]) }
        def metadata(name)
          { "name" => name, "namespace" => @config.kube_namespace, "labels" => labels }
        end

        sig { returns(T::Hash[String, T.untyped]) }
        def container_security_context
          { "allowPrivilegeEscalation" => false, "readOnlyRootFilesystem" => true, "runAsNonRoot" => true,
            "capabilities" => { "drop" => ["ALL"] }, "seccompProfile" => { "type" => "RuntimeDefault" } }
        end

        sig { returns(T::Hash[String, T.untyped]) }
        def fetch_bundle_container
          { "name" => "fetch-bundle", "image" => @config.sandbox_image,
            "command" => ["/bin/sh", "-c", "curl -fsSL \"$FLEET_BUNDLE_URI\" | tar -xz -C #{Environment::BUNDLE_DIR}"],
            "env" => [{ "name" => "FLEET_BUNDLE_URI", "value" => @input.bundle_uri }],
            "securityContext" => container_security_context,
            "volumeMounts" => [{ "name" => "bundle", "mountPath" => Environment::BUNDLE_DIR }],
            "resources" => { "requests" => { "cpu" => "100m", "memory" => "128Mi" },
                             "limits" => { "cpu" => "500m", "memory" => "256Mi" } } }
        end

        # The sandbox worker. Its secrets come from the per-run Secret: the Vault token, and
        # the run's OpenAPPA authority token for the authority relay it serves on the pod's
        # loopback (Fleet::Sandbox::Appa::Relay).
        sig { params(env: T::Hash[String, String], secret_keys: T::Array[String]).returns(T::Hash[String, T.untyped]) }
        def sandbox_container(env, secret_keys)
          env_list = T.let(env.sort.map { |k, v| { "name" => k, "value" => v } }, T::Array[T::Hash[String, T.untyped]])
          secret_keys.each do |key|
            env_list << { "name" => key, "valueFrom" => { "secretKeyRef" => { "name" => secret_name, "key" => key } } }
          end
          # Every sandbox runs the platform base image (ADR-0011): no per-agent or per-CLI image.
          { "name" => "fleet-sandbox", "image" => @config.sandbox_image, "env" => env_list,
            "securityContext" => container_security_context,
            "volumeMounts" => [{ "name" => "bundle", "mountPath" => Environment::BUNDLE_DIR, "readOnly" => true },
                               { "name" => "scratch", "mountPath" => "/tmp" }],
            "resources" => { "requests" => { "cpu" => @plan.sandbox.cpu, "memory" => @plan.sandbox.memory },
                             "limits" => { "cpu" => @plan.sandbox.cpu, "memory" => @plan.sandbox.memory } } }
        end

        # The OpenAPPA runtime sidecar. The upstream image's entrypoint is `appa`
        # (appa-runtime/Dockerfile); `appa runtime` serves (appa-runtime/src/main.rs) with
        # the kagent adapter Fleet's hook client speaks and the listener on localhost only
        # (/hook has no auth). Its trajectory log is on a volume of its own, not the scratch
        # the agent's commands write to. It holds no credential: the authority it consults
        # is the sandbox worker's relay on the same loopback. The v0.38.1 image runs with
        # a read-only root and a foreign uid (checked with podman: --read-only --user 1000).
        sig { returns(T::Hash[String, T.untyped]) }
        def appa_container
          { "name" => "appa-runtime", "image" => @config.appa_runtime_image,
            "args" => ["runtime", "--adapter", AppaIdentity::ADAPTER, "--config", "#{Environment::BUNDLE_DIR}/appa.toml",
                       "--db", "#{APPA_STATE_DIR}/appa.db", "--listen", "127.0.0.1:#{APPA_PORT}"],
            "ports" => [{ "name" => "appa", "containerPort" => APPA_PORT, "protocol" => "TCP" }],
            "securityContext" => container_security_context,
            "volumeMounts" => [{ "name" => "bundle", "mountPath" => Environment::BUNDLE_DIR, "readOnly" => true },
                               { "name" => "appa-state", "mountPath" => APPA_STATE_DIR }],
            "resources" => { "requests" => { "cpu" => "100m", "memory" => "128Mi" },
                             "limits" => { "cpu" => "500m", "memory" => "512Mi" } } }
        end

        sig { returns(T::Hash[String, T.untyped]) }
        def dns_rule
          { "ports" => [{ "protocol" => "UDP", "port" => 53 }, { "protocol" => "TCP", "port" => 53 }],
            "to" => anywhere }
        end

        # Every destination except the node's instance metadata service. Egress rules are
        # OR'ed, so a rule with no `to` (a hostname entry, DNS) would reach IMDS and the
        # node role; each rule names its destinations through this instead.
        sig { returns(T::Array[T::Hash[String, T.untyped]]) }
        def anywhere
          [block("0.0.0.0/0"), block("::/0")]
        end

        # An ipBlock for `cidr` with every metadata address it contains excepted. A block
        # that is nothing but a metadata address is refused: no sandbox may ask for it.
        sig { params(cidr: String).returns(T::Hash[String, T.untyped]) }
        def block(cidr)
          range = IPAddr.new(cidr)
          except = METADATA_CIDRS.select { |m| range.family == IPAddr.new(m).family && range.include?(IPAddr.new(m)) }
          if except.include?("#{range}/#{range.prefix}")
            raise Error, "egress to the instance metadata service (#{cidr}) is never allowed"
          end

          ip_block = { "cidr" => cidr }
          ip_block["except"] = except unless except.empty?
          { "ipBlock" => ip_block }
        end

        sig { params(entry: String).returns(T::Hash[Symbol, T.untyped]) }
        def parse_egress(entry)
          host, _sep, port = entry.rpartition(":")
          unless !host.empty? && port.match?(/\A\d+\z/)
            raise Error, "egress entry #{entry.inspect} must be host:port or cidr:port"
          end

          { host: host, port: Integer(port), cidr: cidr_for(host) }
        end

        sig { params(host: String).returns(T.nilable(String)) }
        def cidr_for(host)
          ip = IPAddr.new(host)
          return host if host.include?("/")

          "#{host}/#{ip.ipv4? ? 32 : 128}"
        rescue IPAddr::InvalidAddressError
          nil
        end

        sig { params(entry: T::Hash[Symbol, T.untyped]).returns(T::Hash[String, T.untyped]) }
        def egress_rule(entry)
          { "ports" => [{ "protocol" => "TCP", "port" => entry[:port] }],
            "to" => entry[:cidr] ? [block(entry[:cidr])] : anywhere }
        end
      end
    end
  end
end
