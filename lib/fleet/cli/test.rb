# typed: strict
# frozen_string_literal: true

require "json"
require "logger"
require "optparse"
require "securerandom"
require "stringio"
require "sorbet-runtime"
require "temporalio/client"
require "temporalio/testing"
require "fleet/controller"
require "fleet/model_config"
require "fleet/agent_test"
require "fleet/cli/harness"

module Fleet
  module CLI
    # `fleet test <agent-dir> [--case NAME]... [--catalog ROOT] [--timeout SECONDS] [--json]
    #                         [--temporal ADDRESS [--namespace NS]] [--database-url URL] [--fake-llm URL]`
    # Validates the agent, then runs each `tests/cases/*.yaml` through the real
    # AgentRunWorkflow with the model, tools and humans played by the case's fixtures
    # (design §15). By default everything is local and throwaway: an ephemeral Temporal
    # dev server, an in-memory registry, and the fake LLM in this process. The options swap
    # in an existing Temporal (in its own namespace, so other workers on the server never
    # see these runs), the Postgres registry, and a running fake LLM, as the end-to-end
    # suite does. Exit 0 when every case passes, 1 on a failing case or an invalid agent,
    # 2 on usage errors.
    class Test
      extend T::Sig

      USAGE = "usage: fleet test <agent-dir> [--case NAME]... [--catalog ROOT] [--timeout SECONDS] [--json] " \
              "[--temporal ADDRESS [--namespace NS]] [--database-url URL] [--fake-llm URL]"
      DEFAULT_NAMESPACE = "fleet-test"
      EPHEMERAL_NAMESPACE = "fleet-test-ephemeral"
      DEFAULT_BOOT_FILE = Harness::DEFAULT_BOOT_FILE
      NAMESPACE_RETENTION_SECONDS = 86_400
      NAMESPACE_READY_MS = 30_000

      # Anything with a `client` and a `shutdown`; a Temporalio::Testing::WorkflowEnvironment by default.
      Environment = T.type_alias { T.untyped }
      EnvironmentFactory = T.type_alias { T.proc.returns(Environment) }

      class Options < T::Struct
        prop :cases, T::Array[String], default: []
        prop :catalog, T.nilable(String), default: nil
        prop :timeout_ms, Integer, default: AgentTest::Runner::DEFAULT_TIMEOUT_MS
        prop :json, T::Boolean, default: false
        prop :temporal, T.nilable(String), default: nil
        prop :namespace, String, default: DEFAULT_NAMESPACE
        prop :database_url, T.nilable(String), default: nil
        prop :fake_llm, T.nilable(String), default: nil
      end

      # A Temporal server this command did not start: there is nothing to shut down.
      class Existing < T::Struct
        extend T::Sig

        const :client, Temporalio::Client

        sig { void }
        def shutdown; end
      end

      sig do
        params(out: T.any(IO, StringIO), env: T::Hash[String, T.nilable(String)],
               environment: T.nilable(EnvironmentFactory)).void
      end
      def initialize(out: $stdout, env: ENV.to_h, environment: nil)
        @out = out
        @env = env
        @environment = T.let(environment || -> { Test.start_local }, EnvironmentFactory)
      end

      # A client for `namespace` on an existing server, registering the namespace when it
      # does not exist and waiting until the frontend serves it.
      sig { params(address: String, namespace: String).returns(Existing) }
      def self.connect(address, namespace)
        service = Temporalio::Client.connect(address, "default").workflow_service
        register_namespace(service, namespace)
        client = Temporalio::Client.connect(address, namespace)
        deadline = now_ms + NAMESPACE_READY_MS
        begin
          client.count_workflows
        rescue Temporalio::Error::RPCError
          raise if now_ms > deadline

          sleep(Rational(1, 4))
          retry
        end
        Existing.new(client: client)
      end

      sig { params(service: T.untyped, namespace: String).void }
      def self.register_namespace(service, namespace)
        service.register_namespace(Temporalio::Api::WorkflowService::V1::RegisterNamespaceRequest.new(
                                     namespace: namespace,
                                     workflow_execution_retention_period:
                                       T.unsafe(Google::Protobuf::Duration).new(seconds: NAMESPACE_RETENTION_SECONDS)
                                   ))
      rescue Temporalio::Error::RPCError => e
        raise unless e.code == Temporalio::Error::RPCError::Code::ALREADY_EXISTS
      end

      sig { returns(Integer) }
      def self.now_ms
        T.cast(Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond), Integer)
      end

      # An ephemeral Temporal dev server. Its banner and logs go to the server process's
      # inherited stdout, so stdout points at /dev/null while it is spawned to keep
      # `--json` output parseable. Its namespace is unique: run rows written to a shared
      # Postgres name it, and no reaper's Temporal server has it, so the reaper leaves
      # those runs alone instead of mistaking a workflow it cannot see for a lost one.
      sig { returns(Temporalio::Testing::WorkflowEnvironment) }
      def self.start_local
        saved = $stdout.dup
        $stdout.reopen(File::NULL, "w")
        Temporalio::Testing::WorkflowEnvironment.start_local(namespace: "#{EPHEMERAL_NAMESPACE}-#{SecureRandom.hex(6)}",
                                                             logger: Logger.new(IO::NULL),
                                                             dev_server_log_level: "error")
      ensure
        $stdout.reopen(saved)
      end

      sig { params(argv: T::Array[String]).returns(Integer) }
      def run(argv)
        options = Options.new
        dir = parse(argv, options)
        return usage if dir.nil?

        cases = AgentTest::Case.load_all(dir, only: options.cases)
        return no_cases(dir, options) if cases.empty?

        plan = build_plan(dir, options)
        return 1 if plan.nil?

        results = run_cases(dir, plan, cases, options)
        options.json ? print_json(plan, results) : print_text(results)
        results.all?(&:passed?) ? 0 : 1
      rescue OptionParser::ParseError, AgentTest::Case::Error => e
        warn "fleet test: #{e.message}"
        2
      rescue Controller::Catalog::Error => e
        warn "fleet test: #{e.message}"
        1
      end

      private

      sig { returns(Integer) }
      def usage
        warn USAGE
        2
      end

      sig { params(dir: String, options: Options).returns(Integer) }
      def no_cases(dir, options)
        unless options.cases.empty?
          warn "fleet test: no case named #{options.cases.join(', ')} under #{dir}/#{AgentTest::Case::CASES_DIR}"
          return 2
        end
        @out.puts "no test cases under #{dir}/#{AgentTest::Case::CASES_DIR}"
        0
      end

      # The RunPlan the controller would build, after the same validation `fleet validate` runs.
      sig { params(dir: String, options: Options).returns(T.nilable(Contracts::RunPlan)) }
      def build_plan(dir, options)
        root, catalog = Harness.validate(dir, options.catalog)
        return nil if catalog.nil?

        Controller::Resolver.resolve(Schema::AgentManifest.load(dir, repo_root: root), catalog)
      end

      sig do
        params(dir: String, plan: Contracts::RunPlan, cases: T::Array[AgentTest::Case], options: Options)
          .returns(T::Array[AgentTest::Runner::Result])
      end
      def run_cases(dir, plan, cases, options)
        address = options.temporal
        environment = address ? Test.connect(address, options.namespace) : @environment.call
        fake_url = options.fake_llm
        model = fake_url ? AgentTest::FakeModel.remote(fake_url) : AgentTest::FakeModel.start
        store = store_factory(options)
        model.route(plan, models: ModelConfig.default(env: @env)) do |router|
          runner = AgentTest::Runner.new(client: environment.client, plan: plan, agent_dir: dir, model: model,
                                         router: router, store: store, timeout_ms: options.timeout_ms)
          cases.map { |c| runner.run(c) }
        end
      ensure
        model&.stop
        environment&.shutdown
      end

      # An in-memory store per case, or one Postgres store for all of them (Harness).
      sig { params(options: Options).returns(AgentTest::Runner::StoreFactory) }
      def store_factory(options)
        Harness.store_factory(options.database_url, @env)
      end

      sig { params(results: T::Array[AgentTest::Runner::Result]).void }
      def print_text(results)
        results.each { |r| print_result(r) }
        failed = results.count { |r| !r.passed? }
        @out.puts "#{results.size} case(s), #{failed} failed"
      end

      # One line per case; a failing case also lists its failures and every call it made.
      sig { params(result: AgentTest::Runner::Result).void }
      def print_result(result)
        outcome = result.outcome
        stats = outcome ? "#{outcome.status}, #{outcome.turns} turns, #{outcome.tool_calls} tool calls, " : ""
        @out.puts "#{result.passed? ? 'PASS' : 'FAIL'} #{result.test_case.name} " \
                  "(#{stats}#{dollars(result.spent_micros)})"
        result.writeups.each { |w| @out.puts "     write-up: #{w.title} #{w.url}" }
        return if result.passed?

        result.failures.each { |f| @out.puts "     - #{f}" }
        result.calls.each { |c| @out.puts "       call #{c.id} #{c.tool} #{c.status} #{JSON.generate(c.arguments)}" }
      end

      sig { params(plan: Contracts::RunPlan, results: T::Array[AgentTest::Runner::Result]).void }
      def print_json(plan, results)
        @out.puts JSON.pretty_generate(
          "agent" => plan.agent.to_s, "passed" => results.all?(&:passed?),
          "cases" => results.map do |r|
            { "name" => r.test_case.name, "passed" => r.passed?, "run_id" => r.run_id, "outcome" => r.outcome&.to_h,
              "cost_micros" => r.spent_micros, "failures" => r.failures,
              "writeups" => r.writeups.map(&:serialize), "calls" => r.calls.map(&:serialize) }
          end
        )
      end

      sig { params(micros: Integer).returns(String) }
      def dollars(micros)
        Harness.dollars(micros)
      end

      sig { params(argv: T::Array[String], options: Options).returns(T.nilable(String)) }
      def parse(argv, options)
        args = argv.dup
        OptionParser.new do |o|
          o.banner = USAGE
          o.on("--case NAME", "Run only this case (tests/cases/NAME.yaml); repeatable") { |v| options.cases << v }
          o.on("--catalog ROOT", "Agents repository root holding tools/ and skills/") { |v| options.catalog = v }
          o.on("--timeout SECONDS", Integer, "Per-case limit before the run is terminated (default 60)") do |v|
            options.timeout_ms = v * 1000
          end
          o.on("--json", "Print the results as JSON") { options.json = true }
          o.on("--temporal ADDRESS", "Use this Temporal server instead of an ephemeral one") do |v|
            options.temporal = v
          end
          o.on("--namespace NAME", "Namespace on --temporal, created if missing (default fleet-test)") do |v|
            options.namespace = v
          end
          o.on("--database-url URL", "Record runs in this Postgres registry instead of memory") do |v|
            options.database_url = v
          end
          o.on("--fake-llm URL", "Load the cases into this running fake LLM instead of one in-process") do |v|
            options.fake_llm = v
          end
        end.parse!(args)
        args.first
      end
    end
  end
end
