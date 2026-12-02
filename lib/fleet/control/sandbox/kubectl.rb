# typed: strict
# frozen_string_literal: true

require "json"
require "open3"
require "yaml"
require "sorbet-runtime"
require "fleet/control/sandbox/backend"

module Fleet
  module Control
    module Sandbox
      # The one place the control worker shells out to kubectl. Specs stub `Open3` here;
      # nothing else in the backend touches a process.
      class Kubectl
        extend T::Sig

        sig { params(binary: String, context: T.nilable(String), namespace: String).void }
        def initialize(binary: "kubectl", context: nil, namespace: "fleet-sandboxes")
          @binary = binary
          @context = context
          @namespace = namespace
        end

        sig { returns(String) }
        attr_reader :namespace

        # Applies a list of manifests as one multi-document YAML stream on stdin, so the
        # Secret carrying the run token never touches disk or a command line.
        sig { params(manifests: T::Array[T::Hash[String, T.untyped]]).void }
        def apply(manifests)
          stream = manifests.map(&:to_yaml).join
          run(["apply", "-f", "-"], stdin: stream)
        end

        # Blocks up to `timeout_seconds` for the pod's Ready condition.
        sig { params(pod: String, timeout_seconds: Integer).returns(T::Boolean) }
        def ready?(pod, timeout_seconds:)
          _, status = capture(["wait", "--for=condition=Ready", "pod/#{pod}", "--timeout=#{timeout_seconds}s"])
          status.success? == true
        end

        sig { params(pod: String).returns(String) }
        def pod_phase(pod)
          out, status = capture(["get", "pod", pod, "-o", "jsonpath={.status.phase}"])
          status.success? ? out.strip : "Unknown"
        end

        # The objects of `kinds` (a comma list) matching the label `selector`, as kubectl's
        # JSON items.
        sig { params(kinds: String, selector: String).returns(T::Array[T::Hash[String, T.untyped]]) }
        def list(kinds, selector)
          items = JSON.parse(run(["get", kinds, "-l", selector, "-o", "json"]))["items"]
          items.is_a?(Array) ? items : []
        end

        sig { params(kind: String, name: String).void }
        def delete(kind, name)
          run(["delete", kind, name, "--ignore-not-found", "--wait=false"])
        end

        private

        sig { params(args: T::Array[String], stdin: T.nilable(String)).returns(String) }
        def run(args, stdin: nil)
          out, status = capture(args, stdin: stdin)
          raise Error, "kubectl #{args.first} failed: #{out.strip}" unless status.success?

          out
        end

        sig { params(args: T::Array[String], stdin: T.nilable(String)).returns([String, Process::Status]) }
        def capture(args, stdin: nil)
          argv = [@binary]
          argv += ["--context", @context] if @context
          argv += ["--namespace", @namespace]
          argv += args
          opts = stdin ? { stdin_data: stdin } : {}
          out, status = T.unsafe(Open3).capture2e(*argv, **opts)
          [out, status]
        end
      end
    end
  end
end
