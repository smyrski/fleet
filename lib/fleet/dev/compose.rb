# typed: strict
# frozen_string_literal: true

require "open3"
require "sorbet-runtime"
require "fleet/dev/config"
require "fleet/dev/ports"

module Fleet
  module Dev
    # `podman compose` on compose.dev.yaml under the configured project. Commands run
    # through `runner` (captured output) or `system` (the terminal's), both replaceable.
    class Compose
      extend T::Sig

      Runner = T.type_alias do
        T.proc.params(env: T::Hash[String, String], argv: T::Array[String], chdir: String).returns([String, T::Boolean])
      end
      System = T.type_alias do
        T.proc.params(env: T::Hash[String, String], argv: T::Array[String], chdir: String).returns(T::Boolean)
      end

      CAPTURE = T.let(lambda do |env, argv, chdir|
        out, status = T.unsafe(Open3).capture2e(env, *argv, chdir: chdir)
        [out, status.success?]
      end, Runner)
      SYSTEM = T.let(->(env, argv, chdir) { T.unsafe(Kernel).system(env, *argv, chdir: chdir) == true }, System)

      sig { params(config: Config, runner: Runner, system: System).void }
      def initialize(config, runner: CAPTURE, system: SYSTEM)
        @config = config
        @runner = runner
        @system = system
      end

      # Starts the configured services (building the fake LLM image the first time), with
      # compose's progress on the terminal.
      sig { void }
      def up
        stream!(profile_args(@config.profiles) + ["up", "-d"] + @config.services)
      end

      # Stops and removes every service of the project, under any profile; `volumes` also
      # deletes the data.
      sig { params(volumes: T::Boolean).void }
      def down(volumes: false)
        stream!(profile_args(Config::PROFILES) + ["down", "--remove-orphans"] + (volumes ? ["-v"] : []))
      end

      # The project's running services.
      sig { returns(T::Array[String]) }
      def running
        capture!(profile_args(Config::PROFILES) + ["ps", "--services", "--filter", "status=running"])
          .lines.map(&:strip).reject(&:empty?)
      end

      sig { returns(String) }
      def ps = capture!(profile_args(Config::PROFILES) + ["ps"])

      # Follows one service's container log on the terminal.
      sig { params(service: String).returns(T::Boolean) }
      def logs(service)
        @system.call(env, base + profile_args(Config::PROFILES) + ["logs", "-f", "--tail", "100", service],
                     @config.root)
      end

      # Host port => container name for every running container on the podman machine, so a
      # port conflict can name its owner.
      sig { returns(T::Hash[Integer, String]) }
      def port_owners
        out, ok = @runner.call({}, ["podman", "ps", "--format", "{{.Names}}\t{{.Ports}}"], @config.root)
        ok ? Ports.owners(out) : {}
      end

      private

      sig { returns(T::Array[String]) }
      def base = ["podman", "compose", "-p", @config.project, "-f", @config.compose_file]

      sig { returns(T::Hash[String, String]) }
      def env = { "PODMAN_COMPOSE_WARNING_LOGS" => "false", **@config.compose_env }

      sig { params(profiles: T::Array[String]).returns(T::Array[String]) }
      def profile_args(profiles) = profiles.flat_map { |p| ["--profile", p] }

      sig { params(args: T::Array[String]).returns(String) }
      def capture!(args)
        argv = base + args
        out, ok = @runner.call(env, argv, @config.root)
        raise Error, "#{argv.join(' ')} failed:\n#{out}" unless ok

        out
      end

      sig { params(args: T::Array[String]).void }
      def stream!(args)
        argv = base + args
        raise Error, "#{argv.join(' ')} failed" unless @system.call(env, argv, @config.root)
      end
    end
  end
end
