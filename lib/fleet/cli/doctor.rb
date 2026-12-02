# typed: strict
# frozen_string_literal: true

require "json"
require "open3"
require "optparse"
require "yaml"
require "fleet/cli/doctor/analysis"

module Fleet
  module CLI
    # `fleet doctor` reports what the local toolchain and the current Kubernetes cluster can
    # support. Its main job in Phase 0 is sandbox runtime discovery: which RuntimeClasses
    # exist, what isolation each provides, and which should map to `strong` and `standard`.
    class Doctor
      extend T::Sig

      RuntimeClassInfo = Analysis::RuntimeClassInfo
      NodeInfo = Analysis::NodeInfo

      sig { void }
      def initialize
        @probe = T.let(false, T::Boolean)
        @skip_cluster = T.let(false, T::Boolean)
        @kubectl = T.let("kubectl", String)
      end

      sig { params(argv: T::Array[String]).returns(Integer) }
      def run(argv)
        parse(argv)
        ok = local_ok?
        ok &= cluster_ok? unless @skip_cluster
        ok ? 0 : 1
      end

      # ---- local toolchain --------------------------------------------------------------

      sig { returns(T::Boolean) }
      def local_ok?
        puts "== Local toolchain"
        checks = [
          ["ruby", "ruby --version", /3\.4/],
          ["bundler", "bundle --version", /./],
          ["podman", "podman --version", /./],
          ["podman machine", "podman info --format '{{.Host.Arch}}'", /./],
          ["temporal cli", "temporal --version", /./],
          ["kubectl", "#{@kubectl} version --client -o json", /gitVersion/],
          ["helm", "helm version --short", /./]
        ]
        all = T.let(true, T::Boolean)
        checks.each do |label, cmd, expect|
          out, status = Open3.capture2e(cmd)
          good = status.success? == true && out.match?(expect)
          all &&= good
          puts format("  %-16s %s  %s", label, good ? "ok  " : "MISS", out.lines.first.to_s.strip)
        end
        all
      end

      # ---- cluster ----------------------------------------------------------------------

      sig { returns(T::Boolean) }
      def cluster_ok?
        puts "== Cluster"
        context, status = Open3.capture2e(@kubectl, "config", "current-context")
        unless status.success?
          puts "  no current kube context; skipping cluster checks (use --skip-cluster to silence)"
          return true
        end
        puts "  context: #{context.strip}"

        print_nodes(fetch_nodes)
        classes = fetch_runtime_classes
        print_classes(classes)
        probe_results = @probe ? probe_classes(classes) : {}

        puts
        puts "  suggested platform config (deploy/platform/values.yaml -> sandbox.runtimeClasses):"
        mapping = Analysis.suggest_mapping(classes, probe_results)
        puts mapping.to_yaml.sub("---\n", "").gsub(/^/, "    ")
        true
      end

      sig { params(nodes: T::Array[NodeInfo]).void }
      def print_nodes(nodes)
        puts "  nodes:"
        nodes.each do |n|
          puts format("    %-28s %-10s %-24s %-32s %s", n.name, n.arch, n.container_runtime, n.os_image,
                      n.kernel)
        end
      end

      sig { params(classes: T::Array[RuntimeClassInfo]).void }
      def print_classes(classes)
        puts "  runtime classes:"
        puts "    (none) -> only hardened runc is available; `strong` agents will be refused" if classes.empty?
        classes.each do |c|
          level = if c.strong
                    "STRONG#{" (#{c.hypervisor})" if c.hypervisor}"
                  else
                    "standard"
                  end
          puts format("    %-20s handler=%-14s family=%-8s %s", c.name, c.handler, c.family, level)
        end
      end

      sig { returns(T::Array[NodeInfo]) }
      def fetch_nodes
        json = kubectl_json("get", "nodes", "-o", "json")
        Analysis.parse_nodes(json)
      end

      sig { returns(T::Array[RuntimeClassInfo]) }
      def fetch_runtime_classes
        json = kubectl_json("get", "runtimeclasses", "-o", "json")
        Analysis.parse_runtime_classes(json)
      end

      # Schedules a tiny pod per RuntimeClass with the sandbox's security contract
      # (read-only root, non-root, no capabilities, tmpfs /tmp) and reports whether it ran.
      sig { params(classes: T::Array[RuntimeClassInfo]).returns(T::Hash[String, T::Boolean]) }
      def probe_classes(classes)
        puts "  probing (one pod per class, ~30s each):"
        classes.to_h do |c|
          name = "fleet-doctor-#{c.name}-#{rand(10_000)}"
          manifest = Analysis.probe_pod_manifest(name, c.name)
          _, st = Open3.capture2e(@kubectl, "apply", "-f", "-", stdin_data: manifest.to_yaml)
          ran = st.success? == true && pod_succeeded?(name)
          Open3.capture2e(@kubectl, "delete", "pod", name, "--ignore-not-found", "--wait=false")
          puts format("    %-20s %s", c.name, ran ? "ran ok" : "FAILED")
          [c.name, ran]
        end
      end

      sig { params(name: String).returns(T::Boolean) }
      def pod_succeeded?(name)
        _, st = Open3.capture2e(@kubectl, "wait", "--for=jsonpath={.status.phase}=Succeeded",
                                "pod/#{name}", "--timeout=60s")
        st.success? == true
      end

      sig { params(args: String).returns(T::Hash[String, T.untyped]) }
      def kubectl_json(*args)
        out, st = T.unsafe(Open3).capture2(@kubectl, *args)
        raise "kubectl #{args.join(' ')} failed" unless st.success?

        JSON.parse(out)
      end

      private

      sig { params(argv: T::Array[String]).void }
      def parse(argv)
        OptionParser.new do |o|
          o.banner = "usage: fleet doctor [--probe] [--skip-cluster] [--kubectl PATH]"
          o.on("--probe", "Schedule a probe pod per RuntimeClass") { @probe = true }
          o.on("--skip-cluster", "Only check the local toolchain") { @skip_cluster = true }
          o.on("--kubectl PATH", "kubectl binary") { |v| @kubectl = v }
        end.parse!(argv)
      end
    end
  end
end
