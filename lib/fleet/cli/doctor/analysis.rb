# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"

module Fleet
  module CLI
    class Doctor
      # Pure, unit-tested analysis of cluster facts: parsing kubectl JSON, classifying
      # RuntimeClass handlers, choosing the strong/standard mapping, and building the probe pod.
      module Analysis
        extend T::Sig

        class RuntimeClassInfo < T::Struct
          const :name, String
          const :handler, String
          const :family, Symbol # :gvisor | :kata | :runc | :unknown
          const :hypervisor, T.nilable(String)
          const :strong, T::Boolean
        end

        class NodeInfo < T::Struct
          const :name, String
          const :os_image, String
          const :kernel, String
          const :container_runtime, String
          const :arch, String
        end

        # Class methods rather than module_function: sorbet-runtime attaches a sig to the
        # instance copy, so the singleton copy module_function creates would run unchecked.
        sig { params(json: T::Hash[String, T.untyped]).returns(T::Array[NodeInfo]) }
        def self.parse_nodes(json)
          Kernel.Array(json["items"]).map do |item|
            info = item.dig("status", "nodeInfo") || {}
            NodeInfo.new(
              name: item.dig("metadata", "name").to_s,
              os_image: info["osImage"].to_s,
              kernel: info["kernelVersion"].to_s,
              container_runtime: info["containerRuntimeVersion"].to_s,
              arch: info["architecture"].to_s
            )
          end
        end

        sig { params(json: T::Hash[String, T.untyped]).returns(T::Array[RuntimeClassInfo]) }
        def self.parse_runtime_classes(json)
          Kernel.Array(json["items"]).map do |item|
            name = item.dig("metadata", "name").to_s
            handler = item["handler"].to_s
            family, hypervisor = classify_handler(handler, name)
            RuntimeClassInfo.new(name: name, handler: handler, family: family, hypervisor: hypervisor,
                                 strong: %i[gvisor kata].include?(family))
          end
        end

        sig { params(handler: String, name: String).returns([Symbol, T.nilable(String)]) }
        def self.classify_handler(handler, name)
          key = "#{handler} #{name}".downcase
          return [:gvisor, nil] if key.include?("runsc") || key.include?("gvisor")

          if key.include?("kata")
            hv = if key.match?(/\bfc\b|firecracker/) then "firecracker"
                 elsif key.include?("clh") || key.include?("cloud-hypervisor") then "cloud-hypervisor"
                 elsif key.include?("qemu") then "qemu"
                 elsif key.include?("dragonball") then "dragonball"
                 end
            return [:kata, hv]
          end
          return [:runc, nil] if key.include?("runc") || key.include?("crun")

          [:unknown, nil]
        end

        # Prefer Kata+Firecracker, then Kata (any VMM), then gVisor for `strong`.
        # `standard` is always the cluster default (no runtimeClassName).
        sig do
          params(classes: T::Array[RuntimeClassInfo], probes: T::Hash[String, T::Boolean])
            .returns(T::Hash[String, T.untyped])
        end
        def self.suggest_mapping(classes, probes)
          usable = classes.select { |c| c.strong && probes.fetch(c.name, true) }
          ranked = usable.sort_by do |c|
            [c.family == :kata ? 0 : 1, c.hypervisor == "firecracker" ? 0 : 1, c.name]
          end
          strong = ranked.first
          {
            "strong" => if strong
                          { "runtimeClassName" => strong.name,
                            "family" => strong.family.to_s,
                            "hypervisor" => strong.hypervisor }
                        end,
            "standard" => { "runtimeClassName" => nil, "family" => "runc" },
            "note" => if strong
                        nil
                      else
                        "no strong isolation class available; agents requesting strong " \
                          "will be refused"
                      end
          }.compact
        end

        sig { params(pod_name: String, runtime_class: String).returns(T::Hash[String, T.untyped]) }
        def self.probe_pod_manifest(pod_name, runtime_class)
          {
            "apiVersion" => "v1", "kind" => "Pod",
            "metadata" => { "name" => pod_name, "labels" => { "app.kubernetes.io/name" => "fleet-doctor" } },
            "spec" => {
              "runtimeClassName" => runtime_class,
              "restartPolicy" => "Never",
              "securityContext" => { "runAsNonRoot" => true, "runAsUser" => 65_532,
                                     "seccompProfile" => { "type" => "RuntimeDefault" } },
              "containers" => [{
                "name" => "probe", "image" => "busybox:1.36",
                "command" => ["sh", "-c", "touch /tmp/ok && ! touch /etc/nope && echo fleet-ok"],
                "securityContext" => { "readOnlyRootFilesystem" => true, "allowPrivilegeEscalation" => false,
                                       "capabilities" => { "drop" => ["ALL"] } },
                "volumeMounts" => [{ "name" => "tmp", "mountPath" => "/tmp" }]
              }],
              "volumes" => [{ "name" => "tmp",
                              "emptyDir" => { "medium" => "Memory", "sizeLimit" => "16Mi" } }]
            }
          }
        end
      end
    end
  end
end
