# typed: strict
# frozen_string_literal: true

require "shellwords"
require "sorbet-runtime"
require "stringio"
require "fleet/dev/config"
require "fleet/dev/secrets"
require "fleet/dev/environment"
require "fleet/dev/compose"
require "fleet/dev/stack"
require "fleet/dev/trigger"

module Fleet
  module Dev
    # `bin/dev <command>`: the local fleet (README "Run fleet locally").
    class CLI
      extend T::Sig

      USAGE = <<~TEXT
        usage: bin/dev <command>

          up                 start the services, migrate, deploy the examples, run Rails + workers (Ctrl-C stops them)
          down               stop a running `up` and the containers; data is kept
          reset              like down, and delete the data (Postgres, Temporal) and generated files
          status             containers, processes, and whether each URL answers
          logs [name]        follow rails, brain or control (default: all three) or a container's log
          seed               redeploy the example agents and reload the fake LLM scenario
          env                print shell exports (eval "$(bin/dev env)"): gateway URL, API token, UI password, ...
          trigger <kind>     start a run: hello ['{"name":"x"}'] | alert | sqs ['{"id":"1"}']

        Settings (environment): FLEET_DEV_LLM=fake|real, FLEET_DEV_VAULT=1, FLEET_DEV_APPA=1,
        FLEET_DEV_SOURCE_DB=1, FLEET_DEV_PROJECT, FLEET_DEV_*_PORT. See README "Run fleet locally".
      TEXT
      PROCESS_LOGS = %w[rails brain control].freeze

      Exec = T.type_alias { T.proc.params(argv: T::Array[String]).returns(T::Boolean) }
      EXEC = T.let(->(argv) { T.unsafe(Kernel).system(*argv) == true }, Exec)
      StackFactory = T.type_alias { T.proc.params(config: Config).returns(Stack) }
      TriggerFactory = T.type_alias { T.proc.params(config: Config, secrets: Secrets).returns(Trigger) }

      # rubocop:disable Metrics/ParameterLists
      sig do
        params(root: String, env: T::Hash[String, T.nilable(String)], out: T.any(IO, StringIO),
               err: T.any(IO, StringIO), stack: T.nilable(StackFactory), trigger: T.nilable(TriggerFactory),
               exec: Exec).void
      end
      def initialize(root:, env: ENV.to_h, out: $stdout, err: $stderr, stack: nil, trigger: nil, exec: EXEC)
        # rubocop:enable Metrics/ParameterLists
        @root = root
        @env = env
        @out = out
        @err = err
        @stack = T.let(stack || ->(config) { Stack.new(config, out: out, providers: -> { providers }) }, StackFactory)
        @trigger = T.let(trigger || ->(config, secrets) { Trigger.new(config, secrets, out: out) }, TriggerFactory)
        @exec = exec
      end

      sig { params(argv: T::Array[String]).returns(Integer) }
      def run(argv)
        command, *args = argv
        return help(command) if command.nil? || %w[help -h --help].include?(command)

        dispatch(command, args, Config.from_env(@env, root: @root))
      rescue Error => e
        @err.puts("bin/dev: #{e.message}")
        1
      end

      private

      sig { params(command: String, args: T::Array[String], config: Config).returns(Integer) }
      def dispatch(command, args, config)
        case command
        when "up" then @stack.call(config).up
        when "down" then @stack.call(config).down
        when "reset" then @stack.call(config).down(volumes: true)
        when "status" then @stack.call(config).status
        when "seed" then @stack.call(config).seed
        when "logs" then logs(config, args.first)
        when "env" then print_env(config)
        when "trigger" then @trigger.call(config, Secrets.load_or_create(config.secrets_path)).run(args[0], args[1])
        else
          @err.puts("bin/dev: unknown command #{command.inspect}\n\n#{USAGE}")
          2
        end
      end

      sig { params(command: T.nilable(String)).returns(Integer) }
      def help(command)
        (command ? @out : @err).puts(USAGE)
        command ? 0 : 2
      end

      sig { params(config: Config, name: T.nilable(String)).returns(Integer) }
      def logs(config, name)
        if name.nil? || PROCESS_LOGS.include?(name)
          files = (name ? [name] : PROCESS_LOGS).map { |n| File.join(config.log_dir, "#{n}.log") }
          return @exec.call(["tail", "-n", "50", "-F", *files]) ? 0 : 1
        end
        Compose.new(config).logs(name) ? 0 : 1
      end

      sig { params(config: Config).returns(Integer) }
      def print_env(config)
        secrets = Secrets.load_or_create(config.secrets_path)
        {
          "FLEET_GATEWAY_URL" => config.gateway_url, "FLEET_API_TOKEN" => secrets.webhook("api"),
          "FLEET_ALERTMANAGER_TOKEN" => secrets.webhook("alertmanager"),
          "FLEET_UI_URL" => "#{config.gateway_url}/ui", "FLEET_UI_PASSWORD" => secrets.ui_password,
          "DATABASE_URL" => config.database_url, "TEMPORAL_ADDRESS" => config.temporal_address,
          "FLEET_DEV_QUEUE_URL" => config.queue_url
        }.each { |key, value| @out.puts("export #{key}=#{Shellwords.escape(value)}") }
        0
      end

      # FLEET_DEV_LLM=real: provider keys from the checkout's `.env` (or the shell).
      sig { returns(T::Hash[String, String]) }
      def providers
        path = File.join(@root, ".env")
        dotenv = if File.file?(path)
                   # The parser alone: `require "dotenv"` loads its Rails hook when Rails is around.
                   require "dotenv/parser"
                   # overwrite: the file's own values, not the process ENV's (the shell is @env)
                   Dotenv::Parser.call(File.read(path), overwrite: true)
                 else
                   {}
                 end
        Environment.providers(dotenv: dotenv.to_h { |k, v| [k.to_s, v.to_s] }, shell: @env)
      end
    end
  end
end
