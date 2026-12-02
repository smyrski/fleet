# typed: strict
# frozen_string_literal: true

require "fileutils"
require "rbconfig"
require "sorbet-runtime"
require "stringio"
require "fleet/dev/config"
require "fleet/dev/secrets"
require "fleet/dev/environment"
require "fleet/dev/ports"
require "fleet/dev/compose"
require "fleet/dev/health"
require "fleet/dev/supervisor"
require "fleet/dev/banner"

module Fleet
  module Dev
    # `bin/dev up`, `down`, `reset`, `seed` and `status`: the compose services, the
    # database, the example agents, and the supervised Rails server and workers.
    class Stack # rubocop:disable Metrics/ClassLength
      extend T::Sig

      # The supervised processes: argv after the Ruby binary, and the log line (or nil: the
      # health check) that says each is ready.
      PROCESSES = %w[rails brain control].freeze
      READY = T.let({ "brain" => /brain worker polling/, "control" => /fleet-control polling/ }.freeze,
                    T::Hash[String, Regexp])

      # Shell-like hooks, replaceable in specs: run a command on the terminal, install the
      # Ctrl-C handler, and pause between supervision checks.
      System = T.type_alias do
        T.proc.params(env: T::Hash[String, T.nilable(String)], argv: T::Array[String], chdir: String)
         .returns(T::Boolean)
      end
      Trap = T.type_alias { T.proc.params(handler: T.proc.void).void }
      Sleeper = T.type_alias { T.proc.params(ms: Integer).void }
      Alive = T.type_alias { T.proc.params(pid: Integer).returns(T::Boolean) }
      Kill = T.type_alias { T.proc.params(signal: String, pid: Integer).void }

      SYSTEM = T.let(->(env, argv, chdir) { T.unsafe(Kernel).system(env, *argv, chdir: chdir) == true }, System)
      TRAP = T.let(lambda do |handler|
        %w[INT TERM].each { |sig| Signal.trap(sig) { handler.call } }
      end, Trap)
      ALIVE = T.let(lambda do |pid|
        Process.kill(0, pid)
        true
      rescue Errno::ESRCH
        false
      rescue Errno::EPERM
        true
      end, Alive)
      KILL = T.let(->(signal, pid) { Process.kill(signal, pid) }, Kill)

      # rubocop:disable Metrics/ParameterLists
      sig do
        params(config: Config, out: T.any(IO, StringIO), compose: Compose, health: Health,
               supervisor: T.nilable(Supervisor), system: System, trap: Trap, sleeper: Sleeper, alive: Alive,
               kill: Kill, providers: T.nilable(T.proc.returns(T::Hash[String, String])),
               ruby: String).void
      end
      def initialize(config, out: $stdout, compose: Compose.new(config), health: Health.new, supervisor: nil,
                     system: SYSTEM, trap: TRAP, sleeper: Health::SLEEP, alive: ALIVE, kill: KILL, providers: nil,
                     ruby: RbConfig.ruby)
        # rubocop:enable Metrics/ParameterLists
        @config = config
        @out = out
        @compose = compose
        @health = health
        @supervisor = T.let(supervisor || Supervisor.new(root: config.root, log_dir: config.log_dir, out: out,
                                                         color: out.tty?), Supervisor)
        @system = system
        @trap = trap
        @sleeper = sleeper
        @alive = alive
        @kill = kill
        @providers = providers
        @ruby = ruby
        @stop = T.let(false, T::Boolean)
      end

      sig { returns(String) }
      def pid_path = File.join(@config.work_dir, "dev.pid")

      # The pid of a running `bin/dev up` for this project, or nil.
      sig { returns(T.nilable(Integer)) }
      def running_pid
        pid = Integer(File.read(pid_path).strip, exception: false) if File.file?(pid_path)
        pid if pid && @alive.call(pid)
      end

      # Brings everything up, prints the banner, and supervises until Ctrl-C (or until a
      # process dies). Returns the exit status.
      sig { returns(Integer) }
      def up
        pid = running_pid
        raise Error, "bin/dev up is already running for #{@config.project} (pid #{pid}); use that terminal" if pid

        env = environment
        start_services(env)
        prepare(env)
        @trap.call(-> { @stop = true })
        start_processes(env)
        FileUtils.mkdir_p(@config.work_dir)
        File.write(pid_path, "#{Process.pid}\n")
        @out.puts(Banner.new(@config, secrets).to_s)
        supervise
      ensure
        stop_processes
      end

      # Stops a running `bin/dev up` (as Ctrl-C would) and the containers; `volumes` also
      # deletes their data, and the generated files except the secrets.
      sig { params(volumes: T::Boolean).returns(Integer) }
      def down(volumes: false)
        stop_supervisor
        Supervisor.kill_sandboxes(@config.sandbox_root)
        @compose.down(volumes: volumes)
        clean_work_dir if volumes
        done = volumes ? "containers, volumes and generated files removed (secrets kept)" : "stopped; data kept"
        @out.puts("#{@config.project}: #{done}")
        0
      end

      # Redeploys the example agents and reloads the fake LLM's scenario.
      sig { returns(Integer) }
      def seed
        task!(environment, "dev:seed")
        0
      end

      sig { returns(Integer) }
      def status
        @out.puts(@compose.ps)
        pid = running_pid
        @out.puts(pid ? "processes: running (bin/dev up, pid #{pid})" : "processes: not running")
        endpoints.each do |name, (url, password)|
          state = reachable?(url, password) ? "up" : "down"
          @out.puts(format("%-12<name>s %-4<state>s %<url>s", name: name, state: state, url: url))
        end
        0
      end

      private

      sig { params(url: String, password: T.nilable(String)).returns(T::Boolean) }
      def reachable?(url, password)
        Health.http(url, password: password).call
      rescue StandardError
        false
      end

      sig { returns(Secrets) }
      def secrets
        @secrets ||= T.let(Secrets.load_or_create(@config.secrets_path), T.nilable(Secrets))
      end

      sig { returns(Environment) }
      def environment
        providers = @config.fake_llm? ? {} : T.must(@providers).call
        Environment.new(@config, secrets, providers: providers)
      end

      sig { returns(T::Hash[String, [String, T.nilable(String)]]) }
      def endpoints
        list = { "gateway" => ["#{@config.gateway_url}/healthz", nil],
                 "web UI" => ["#{@config.gateway_url}/ui", secrets.ui_password],
                 "temporal UI" => [@config.url("temporal_ui"), nil] }
        list["fake LLM"] = ["#{@config.url('fake_llm')}/_fake/health", nil] if @config.fake_llm?
        list
      end

      # Checks the ports, writes the files the services read, starts them and waits.
      sig { params(env: Environment).void }
      def start_services(env)
        running = @compose.running
        Ports.check!(@config.host_ports(@config.services - running),
                     variables: Config::PORTS.transform_values(&:first), owners: @compose.port_owners)
        write_appa_policy if @config.appa
        env.write_model_config
        @compose.up
        wait_for_services
      end

      sig { void }
      def wait_for_services
        @health.wait("Postgres at #{@config.database_url}", &Health.postgres(@config.database_url))
        @health.wait("Temporal at #{@config.temporal_address}", &Health.temporal(@config.temporal_address))
        @health.wait("the Temporal UI", &Health.http(@config.url("temporal_ui")))
        @health.wait("ElasticMQ", &Health.tcp(@config.ports.fetch("sqs")))
        wait_for_optional_services
      end

      sig { void }
      def wait_for_optional_services
        @health.wait("the fake LLM", &Health.http("#{@config.url('fake_llm')}/_fake/health")) if @config.fake_llm?
        @health.wait("the source database", &Health.postgres(@config.source_database_url)) if @config.source_db
        @health.wait("Vault", &Health.http("#{@config.url('vault')}/v1/sys/health")) if @config.vault
        @health.wait("the OpenAPPA runtime", &Health.http("#{@config.url('appa')}/health")) if @config.appa
      end

      # Migrates the registry and seeds it (Rails tasks, so they run in the app).
      sig { params(env: Environment).void }
      def prepare(env)
        task!(env, "db:prepare")
        task!(env, "dev:seed")
      end

      sig { params(env: Environment, task: String).void }
      def task!(env, task)
        argv = [@ruby, "bin/rails", task]
        raise Error, "bin/rails #{task} failed" unless @system.call(env.common, argv, @config.root)
      end

      sig { params(env: Environment).void }
      def start_processes(env)
        PROCESSES.each { |name| @supervisor.start(name, [@ruby, *command(name)], env.for(name)) }
        READY.each do |name, pattern|
          @health.wait("#{name} to start") do
            check_startup!
            File.read(@supervisor.log_path(name)).match?(pattern)
          end
        end
        @health.wait("the Rails server") do
          check_startup!
          Health.http("#{@config.gateway_url}/healthz").call
        end
      end

      sig { params(name: String).returns(T::Array[String]) }
      def command(name)
        case name
        when "rails" then ["bin/rails", "server", "-b", "127.0.0.1", "-p", @config.ports.fetch("rails").to_s,
                           "-P", File.join(@config.work_dir, "rails.pid")]
        else ["bin/fleet-#{name}"]
        end
      end

      # A startup probe guard: raises (ending the wait) on Ctrl-C or once any process exited.
      sig { void }
      def check_startup!
        raise Error, "interrupted" if @stop

        dead = @supervisor.exited
        raise Error, "#{dead} exited during startup; see #{@supervisor.log_path(dead)}" if dead
      end

      # Waits for Ctrl-C or a process to exit. A process exiting stops the rest.
      sig { returns(Integer) }
      def supervise
        loop do
          return 0 if @stop

          dead = @supervisor.exited
          if dead
            @out.puts("#{dead} exited (#{@supervisor.status(dead)}); stopping. Log: #{@supervisor.log_path(dead)}")
            return 1
          end
          @sleeper.call(200)
        end
      end

      sig { void }
      def stop_processes
        return if @supervisor.names.empty?

        @out.puts("stopping #{@supervisor.names.join(', ')}...")
        @supervisor.stop_all
        Supervisor.kill_sandboxes(@config.sandbox_root)
        FileUtils.rm_f(pid_path)
        @out.puts("stopped. Containers keep running: bin/dev down stops them.")
      end

      # Interrupts a running `bin/dev up` and waits up to 30 s for it to exit.
      sig { void }
      def stop_supervisor
        pid = running_pid
        return unless pid

        @kill.call("INT", pid)
        150.times do
          break unless @alive.call(pid)

          @sleeper.call(200)
        end
      end

      sig { void }
      def clean_work_dir
        keep = File.expand_path(@config.secrets_path)
        Dir.glob(File.join(@config.work_dir, "*")).each { |path| FileUtils.rm_rf(path) unless path == keep }
      end

      # The policy the shared OpenAPPA runtime loads: the triage example's generated appa.toml.
      sig { void }
      def write_appa_policy
        require "fleet/controller"
        agent = File.join(@config.root, "examples", "k8s-alert-triage")
        catalog = Controller::Catalog.load(Controller::Catalog.detect_root(agent))
        result = Controller::Bundle.build(agent, catalog, out_dir: File.join(@config.work_dir, "appa", "bundle"))
        FileUtils.mkdir_p(File.dirname(@config.appa_policy_path))
        File.write(@config.appa_policy_path, result.appa_toml)
      end
    end
  end
end
