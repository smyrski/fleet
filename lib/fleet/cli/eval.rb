# typed: strict
# frozen_string_literal: true

require "json"
require "optparse"
require "stringio"
require "tmpdir"
require "sorbet-runtime"
require "fleet/agent_test"
require "fleet/brain/worker"
require "fleet/cli/eval_report"
require "fleet/cli/harness"
require "fleet/cli/test"
require "fleet/model_config"

module Fleet
  module CLI
    # `fleet eval <candidate-dir> [--case NAME]... [--mode replay|live] [--judge ALIAS] [--min-score PCT] [--json]
    #                             [--temporal ADDRESS [--namespace NS]] [--database-url URL] [--fake-llm URL]`
    # Replay evals (design §15): runs the candidate agent's recorded cases
    # (`tests/cases/*.yaml`, typically written by `fleet record`) through the real
    # workflow and scores each one (AgentTest::Eval): its assertions, the judge model's
    # rubric score, and its cost, turns and tool calls against the recorded baseline.
    # `--mode replay` (the default) serves the recorded model turns from the fake LLM;
    # `--mode live` calls the candidate's model through the platform router (or the
    # already-scripted fake at `--fake-llm`) and replays only tool results. The candidate
    # is built into a bundle first, so results carry the bundle hash the controller will
    # deploy; with `--database-url` they are written to the registry, where a canary with
    # `require_eval` looks for them. Exit 0 when every case passes (and every rubric score
    # reaches `--min-score` percent), 1 otherwise or on an invalid agent, 2 on usage errors.
    class Eval
      extend T::Sig

      USAGE = "usage: fleet eval <candidate-dir> [--case NAME]... [--mode replay|live] [--judge ALIAS] " \
              "[--min-score PCT] [--catalog ROOT] [--timeout SECONDS] [--json] [--temporal ADDRESS " \
              "[--namespace NS]] [--database-url URL] [--fake-llm URL]"

      Router = Brain::ModelRouter
      RouterFactory = T.type_alias { T.proc.returns(Router) }
      Results = T.type_alias { T::Array[AgentTest::Eval::CaseResult] }

      class Options < T::Struct
        prop :mode, String, default: AgentTest::Eval::REPLAY
        prop :judge, T.nilable(String), default: nil
        prop :min_score, T.nilable(Integer), default: nil
        prop :test, Test::Options, factory: -> { Test::Options.new }
      end

      sig do
        params(out: T.any(IO, StringIO), env: Harness::Env, environment: T.nilable(Test::EnvironmentFactory),
               live_router: T.nilable(RouterFactory)).void
      end
      def initialize(out: $stdout, env: ENV.to_h, environment: nil, live_router: nil)
        @out = out
        @env = env
        @environment = T.let(environment || -> { Test.start_local }, Test::EnvironmentFactory)
        @live_router = T.let(live_router || -> { Eval.live_router(env) }, RouterFactory)
      end

      # The production router: providers configured from the environment as the brain does.
      sig { params(env: Harness::Env).returns(Router) }
      def self.live_router(env)
        Brain::Worker.configure_llm(Brain::Worker.config_from_env(env))
        Router.new(models: ModelConfig.default(env: env), env: env)
      end

      sig { params(argv: T::Array[String]).returns(Integer) }
      def run(argv)
        options = Options.new
        dir = parse(argv, options)
        return usage if dir.nil?

        cases = AgentTest::Case.load_all(dir, only: options.test.cases)
        return usage("no cases under #{dir}/#{AgentTest::Case::CASES_DIR}") if cases.empty?

        built = build(dir, options.test.catalog)
        return 1 if built.nil?

        plan, bundle_hash = built
        eval_id, results = run_cases(dir, plan, bundle_hash, cases, options)
        report(EvalReport.new(agent: plan.agent, bundle_hash: bundle_hash, eval_id: eval_id, mode: options.mode,
                              min_score: options.min_score), results, json: options.test.json)
      rescue OptionParser::ParseError, AgentTest::Case::Error, ArgumentError => e
        usage("fleet eval: #{e.message}")
      rescue Controller::Catalog::Error, Controller::ScriptIntrospector::Error => e
        warn "fleet eval: #{e.message}"
        1
      end

      private

      # Prints the results; returns the exit code.
      sig { params(report: EvalReport, results: Results, json: T::Boolean).returns(Integer) }
      def report(report, results, json:)
        json ? report.json(@out, results) : report.text(@out, results)
        results.all? { |r| report.ok?(r) } ? 0 : 1
      end

      sig { params(message: String).returns(Integer) }
      def usage(message = USAGE)
        warn message
        2
      end

      # The candidate's RunPlan and bundle hash, from a bundle built as the controller
      # would build it on merge.
      sig { params(dir: String, catalog_root: T.nilable(String)).returns(T.nilable([Contracts::RunPlan, String])) }
      def build(dir, catalog_root)
        root, catalog = Harness.validate(dir, catalog_root)
        return nil if catalog.nil?

        Dir.mktmpdir("fleet-eval") do |out|
          built = Controller::Bundle.build(dir, catalog, out_dir: out, repo_root: root)
          [Contracts::RunPlan.from_hash(built.manifest.fetch("plan")), built.bundle_hash]
        end
      end

      sig do
        params(dir: String, plan: Contracts::RunPlan, bundle_hash: String, cases: T::Array[AgentTest::Case],
               options: Options).returns([String, Results])
      end
      def run_cases(dir, plan, bundle_hash, cases, options)
        test = options.test
        address = test.temporal
        environment = address ? Test.connect(address, test.namespace) : @environment.call
        factory = Harness.store_factory(test.database_url, @env)
        judge_model = options.judge || AgentTest::Judge.model_from_env(@env)
        route(plan, judge_model, options) do |router, fake|
          runner = AgentTest::Runner.new(client: environment.client, plan: plan, agent_dir: dir, model: fake,
                                         router: router, store: factory, timeout_ms: test.timeout_ms)
          judge = AgentTest::Judge.new(router: router, model: judge_model)
          evaluation = AgentTest::Eval.new(runner: runner, judge: judge, mode: options.mode)
          results = cases.map { |c| evaluation.run(c) }
          persist(evaluation, results, test.database_url ? factory.call : nil, plan.agent, bundle_hash)
          [evaluation.eval_id, results]
        end
      ensure
        environment&.shutdown
      end

      # Writes the results to the registry when one was given (`--database-url`).
      sig do
        params(evaluation: AgentTest::Eval, results: Results, store: T.nilable(Registry::Store),
               agent: Contracts::AgentRef, bundle_hash: String).void
      end
      def persist(evaluation, results, store, agent, bundle_hash)
        return if store.nil?

        results.each do |r|
          store.releases.record_eval_result(evaluation.record(r, agent: agent, bundle_hash: bundle_hash))
        end
      end

      # Yields the router and, in replay mode, the fake LLM serving the recorded turns. The
      # judge alias joins the plan's fallbacks so the fake has a registry stand-in for it.
      sig do
        params(plan: Contracts::RunPlan, judge: String, options: Options,
               blk: T.proc.params(router: Router, fake: T.nilable(AgentTest::FakeModel)).returns([String, Results]))
          .returns([String, Results])
      end
      def route(plan, judge, options, &blk)
        url = options.test.fake_llm
        replay = options.mode == AgentTest::Eval::REPLAY
        return blk.call(@live_router.call, nil) if url.nil? && !replay

        fake = url ? AgentTest::FakeModel.remote(url) : AgentTest::FakeModel.start
        model = plan.model.to_h.merge("fallbacks" => plan.model.fallbacks + [judge])
        routed = Contracts::RunPlan.from_hash(plan.to_h.merge("model" => model))
        fake.route(routed, models: ModelConfig.default(env: @env)) { |router| blk.call(router, replay ? fake : nil) }
      ensure
        fake&.stop
      end

      sig { params(argv: T::Array[String], options: Options).returns(T.nilable(String)) }
      def parse(argv, options)
        args = argv.dup
        OptionParser.new do |o|
          o.banner = USAGE
          o.on("--mode MODE", AgentTest::Eval::MODES, "replay (default) or live") { |v| options.mode = v }
          o.on("--judge ALIAS", "Judge model (default FLEET_JUDGE_MODEL or default-fast)") { |v| options.judge = v }
          o.on("--min-score PCT", Integer, "Fail a case whose rubric score is below PCT percent") do |v|
            options.min_score = v
          end
          shared_options(o, options.test)
        end.parse!(args)
        args.first
      end

      # The options `fleet eval` shares with `fleet test`.
      sig { params(parser: OptionParser, test: Test::Options).void }
      def shared_options(parser, test)
        parser.on("--case NAME", "Run only this case; repeatable") { |v| test.cases << v }
        parser.on("--catalog ROOT", "Agents repository root holding tools/ and skills/") { |v| test.catalog = v }
        parser.on("--timeout SECONDS", Integer, "Per-case limit (default 60)") { |v| test.timeout_ms = v * 1000 }
        parser.on("--json", "Print the results as JSON") { test.json = true }
        parser.on("--temporal ADDRESS", "Use this Temporal server instead of an ephemeral one") do |v|
          test.temporal = v
        end
        parser.on("--namespace NAME", "Namespace on --temporal (default fleet-test)") { |v| test.namespace = v }
        parser.on("--database-url URL", "Record runs and eval results in this registry") { |v| test.database_url = v }
        parser.on("--fake-llm URL", "Use this running fake LLM") { |v| test.fake_llm = v }
      end
    end
  end
end
