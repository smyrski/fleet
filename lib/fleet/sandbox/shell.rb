# typed: strict
# frozen_string_literal: true

require "fileutils"
require "sorbet-runtime"
require "fleet/call_credentials"
require "fleet/contracts"
require "fleet/sandbox/subprocess"

module Fleet
  module Sandbox
    # The `shell` tool (design §9.3, ADR-0011): text work on tool output. Every pipeline
    # segment is matched against the YAML CliPolicy in order deny -> require_approval ->
    # allow, default deny. Allowed commands run through /bin/sh in a fresh process group under
    # a scratch directory, with an environment of PATH, HOME/TMPDIR under the scratch
    # directory and LANG, and nothing else: no credential, no Vault or mount token, nothing
    # from the sandbox worker's own environment. Operational tools are platform tool services
    # (design §9.2), never commands.
    #
    # Network: with `network: "isolated"` (FLEET_SHELL_NETWORK, which control sets for every
    # Kubernetes sandbox) each command runs in a network namespace of its own, holding only a
    # loopback that is down (`unshare --net --map-root-user`: an unprivileged user namespace,
    # so no capability is needed), so it cannot reach the platform endpoints the pod's
    # NetworkPolicy opens for the sandbox worker. If the sandbox cannot create one, the shell
    # refuses to run rather than run with the pod's network. `host` (local sandboxes, where a
    # Linux user namespace may be unavailable and macOS has none) runs commands with the
    # host's network.
    class Shell
      extend T::Sig

      # The shell cannot run as configured (no network namespace for an isolated shell).
      class Error < StandardError; end

      ISOLATED = "isolated"
      HOST = "host"
      NETWORKS = T.let([ISOLATED, HOST].freeze, T::Array[String])
      ISOLATE = %w[unshare --net --map-root-user].freeze

      class Verdict < T::Struct
        const :action, String # allow | deny | require_approval
        const :segment, String
        const :pattern, T.nilable(String), default: nil

        extend T::Sig

        sig { returns(String) }
        def reason
          case action
          when "allow" then "allowed by #{pattern.inspect}"
          when "require_approval" then "#{segment.inspect} requires approval (#{pattern.inspect})"
          when "deny"
            return "#{segment.inspect} matches no allow pattern" if pattern.nil?

            "#{segment.inspect} denied by #{pattern.inspect}"
          else "#{segment.inspect}: #{action}"
          end
        end
      end

      class Run < T::Struct
        const :stdout, String
        const :stderr, String
        const :exit_code, T.nilable(Integer)
        const :timed_out, T::Boolean
        const :canceled, T::Boolean
        const :duration_ms, Integer
      end

      # ---- policy -----------------------------------------------------------------------

      # Pipeline segments (`a | b && c` => ["a", "b", "c"]), quoting intact (CallCredentials).
      sig { params(command: String).returns(T::Array[String]) }
      def self.segments(command)
        CallCredentials.segments(command)
      end

      # The strictest verdict across all segments: any deny wins, then require_approval.
      sig { params(command: String, policy: Fleet::Contracts::CliPolicy).returns(Verdict) }
      def self.evaluate(command, policy)
        verdicts = segments(command).map { |segment| evaluate_segment(segment, policy) }
        return Verdict.new(action: "deny", segment: command) if verdicts.empty?

        verdicts.find { |v| v.action == "deny" } || verdicts.find { |v| v.action == "require_approval" } ||
          T.must(verdicts.first)
      end

      sig { params(segment: String, policy: Fleet::Contracts::CliPolicy).returns(Verdict) }
      def self.evaluate_segment(segment, policy)
        { "deny" => policy.deny, "require_approval" => policy.require_approval, "allow" => policy.allow }
          .each do |action, patterns|
          pattern = patterns.find { |p| Regexp.new(p).match?(segment) }
          return Verdict.new(action: action, segment: segment, pattern: pattern) unless pattern.nil?
        end
        Verdict.new(action: "deny", segment: segment)
      end

      # ---- execution --------------------------------------------------------------------

      sig { params(policy: Fleet::Contracts::CliPolicy, scratch_dir: String, path: String, network: String).void }
      def initialize(policy:, scratch_dir: "/tmp/fleet/shell", path: ENV.fetch("PATH", "/usr/local/bin:/usr/bin:/bin"),
                     network: HOST)
        raise ArgumentError, "shell network #{network.inspect} is not one of #{NETWORKS.join(', ')}" unless
          NETWORKS.include?(network)

        @policy = policy
        @scratch_dir = scratch_dir
        @path = path
        @network = network
        @isolation_checked = T.let(false, T::Boolean)
      end

      sig { params(command: String).returns(Verdict) }
      def evaluate(command)
        self.class.evaluate(command, @policy)
      end

      # Runs an already-authorised command. Callers evaluate policy first.
      sig do
        params(command: String, timeout: Numeric, heartbeat: T.nilable(T.proc.void),
               canceled: T.nilable(T.proc.returns(T::Boolean))).returns(Run)
      end
      def run(command, timeout:, heartbeat: nil, canceled: nil)
        FileUtils.mkdir_p(@scratch_dir)
        check_isolation! if @network == ISOLATED
        options = Subprocess::Options.new(env: env, timeout: timeout.to_f, chdir: @scratch_dir, heartbeat: heartbeat,
                                          canceled: canceled)
        result = Subprocess.run(argv(command), options)
        Run.new(stdout: result.stdout, stderr: result.stderr, exit_code: result.exit_code, timed_out: result.timed_out,
                canceled: result.canceled, duration_ms: result.duration_ms)
      end

      # How a command is started: in its own network namespace when the shell is isolated.
      sig { params(command: String).returns(T::Array[String]) }
      def argv(command)
        shell = ["/bin/sh", "-c", command]
        @network == ISOLATED ? [*ISOLATE, *shell] : shell
      end

      # Once per shell: an isolated shell that cannot create a network namespace refuses to
      # run, rather than run with the pod's network.
      sig { void }
      def check_isolation!
        return if @isolation_checked

        probe = begin
          Subprocess.run([*ISOLATE, "/bin/true"], Subprocess::Options.new(env: env, timeout: 10.0, chdir: @scratch_dir))
        rescue SystemCallError => e
          Subprocess::Result.new(stdout: "", stderr: e.message, exit_code: nil)
        end
        unless probe.exit_code&.zero?
          raise Error, "this sandbox cannot give the shell a network namespace of its own " \
                       "(#{probe.stderr.strip.lines.first.to_s.strip}); the shell refuses to run with the pod's network"
        end

        @isolation_checked = true
      end

      # The whole environment a command gets.
      sig { returns(T::Hash[String, String]) }
      def env
        { "PATH" => @path, "HOME" => @scratch_dir, "TMPDIR" => @scratch_dir, "LANG" => "C.UTF-8" }
      end
    end
  end
end
