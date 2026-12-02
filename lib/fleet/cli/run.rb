# typed: strict
# frozen_string_literal: true

require "json"
require "optparse"
require "securerandom"
require "stringio"
require "time"
require "fleet/contracts"
require "fleet/registry"
require "fleet/control"
require "fleet/brain"

module Fleet
  module CLI
    # `fleet run --local --bundle <dir> --input '<json>'`: execute an agent bundle against a
    # local Temporal dev server with a local sandbox process (design §15). Without `--local`
    # a run is a gateway concern (`POST /api/runs`), and the command says so.
    class Run
      extend T::Sig

      class Options < T::Struct
        prop :local, T::Boolean, default: false
        prop :bundle, T.nilable(String), default: nil
        prop :input, T::Hash[String, T.untyped], default: {}
        prop :temporal, String, default: "localhost:7233"
        prop :namespace, String, default: "default"
        prop :vault, T::Boolean, default: true
        prop :sandbox_root, T.nilable(String), default: nil
      end

      Connector = T.type_alias { T.proc.params(address: String, namespace: String).returns(Temporalio::Client) }
      RunnerFactory = T.type_alias do
        T.proc.params(client: Temporalio::Client, store: Registry::Store, config: Control::Config)
         .returns(Control::LocalRunner)
      end

      sig do
        params(env: T::Hash[String, T.nilable(String)], out: T.any(IO, StringIO), connect: Connector,
               runner_factory: T.nilable(RunnerFactory)).void
      end
      def initialize(env: ENV.to_h, out: $stdout, connect: ->(a, n) { Temporalio::Client.connect(a, n) },
                     runner_factory: nil)
        @env = env
        @out = out
        @connect = connect
        @runner_factory = T.let(runner_factory || default_runner_factory, RunnerFactory)
      end

      sig { params(argv: T::Array[String]).returns(Integer) }
      def run(argv)
        options = parse(argv)
        unless options.local
          @out.puts "fleet run: remote runs are started through the gateway API (POST /api/runs); " \
                    "use `fleet run --local --bundle <dir> --input '<json>'` to run here."
          return 2
        end
        bundle = options.bundle
        if bundle.nil?
          @out.puts "fleet run --local: --bundle <dir-with-manifest.json> is required"
          return 2
        end

        run_input = build_run_input(bundle, options.input)
        config = build_config(options)
        client = @connect.call(options.temporal, options.namespace)
        outcome = @runner_factory.call(client, Registry::MemoryStore.new, config).run(run_input)
        outcome.status == Contracts::RunStatus::SUCCEEDED ? 0 : 1
      rescue OptionParser::ParseError, ArgumentError, JSON::ParserError, Errno::ENOENT => e
        @out.puts "fleet run: #{e.message}"
        2
      end

      # A RunInput from a built bundle: `manifest.json` carries the serialized RunPlan under
      # "plan"; the trigger is a synthetic `api` event with the given payload; lineage root
      # is the run itself; the bundle is served to the sandbox as a file:// directory.
      sig { params(bundle_dir: String, payload: T::Hash[String, T.untyped]).returns(Contracts::RunInput) }
      def build_run_input(bundle_dir, payload)
        manifest = JSON.parse(File.read(File.join(bundle_dir, "manifest.json")))
        plan_hash = manifest["plan"]
        raise ArgumentError, "#{bundle_dir}/manifest.json has no \"plan\" key" unless plan_hash.is_a?(Hash)

        plan = Contracts::RunPlan.from_hash(plan_hash)
        run_id = "run_#{SecureRandom.hex(8)}"
        trigger = Contracts::TriggerEvent.new(
          id: "evt_#{SecureRandom.hex(8)}", source: "api", received_at: Time.now.utc.iso8601, agent: plan.agent,
          dedupe_key: "local:#{run_id}", caller: Contracts::Caller.new(type: "user", id: @env["USER"] || "local"),
          payload: payload, labels: { "local" => "true" }
        )
        Contracts::RunInput.new(run_id: run_id, plan: plan, trigger: trigger,
                                lineage: Contracts::Lineage.new(root_run_id: run_id),
                                bundle_uri: "file://#{File.expand_path(bundle_dir)}")
      end

      # The brain worker for a local run: provider keys from the environment, a model registry
      # refresh, the platform model config, and the run's shared registry store as its transcript store.
      sig { params(env: T::Hash[String, T.nilable(String)]).returns(Control::LocalRunner::WorkerFactory) }
      def self.brain_factory(env)
        brain = Brain::Worker.config_from_env(env)
        Brain::Worker.configure_llm(brain)
        Brain::RegistryRefresh.run(path: brain.registry_snapshot_path)
        models = ModelConfig.load(brain.model_config_path)
        lambda do |client, store|
          Brain::Worker.build(client: client, registry: store,
                              router: Brain::ModelRouter.new(models: models, env: env, logger: Logger.new($stderr)))
        end
      end

      private

      sig { returns(RunnerFactory) }
      def default_runner_factory
        out = @out
        env = @env
        lambda do |client, store, config|
          Control::LocalRunner.new(client: client, store: store, config: config, out: out,
                                   worker_factories: { brain: Run.brain_factory(env) })
        end
      end

      sig { params(options: Options).returns(Control::Config) }
      def build_config(options)
        env = @env.merge("FLEET_SANDBOX_MODE" => "local", "TEMPORAL_ADDRESS" => options.temporal,
                         "TEMPORAL_NAMESPACE" => options.namespace)
        env["FLEET_SANDBOX_ROOT"] = T.must(options.sandbox_root) if options.sandbox_root
        unless options.vault
          env.delete("VAULT_ADDR")
          env.delete("VAULT_TOKEN")
        end
        Control::Config.from_env(env)
      end

      sig { params(argv: T::Array[String]).returns(Options) }
      def parse(argv)
        options = Options.new
        OptionParser.new do |o|
          o.banner = "usage: fleet run --local --bundle DIR --input JSON [--temporal HOST:PORT] [--namespace NS] " \
                     "[--sandbox-root DIR] [--no-vault]"
          o.on("--local", "Run here against a local Temporal dev server") { options.local = true }
          o.on("--bundle DIR", "Built bundle directory containing manifest.json") { |v| options.bundle = v }
          o.on("--input JSON", "Trigger payload as a JSON object") { |v| options.input = parse_input(v) }
          o.on("--temporal ADDRESS", "Temporal frontend address") { |v| options.temporal = v }
          o.on("--namespace NAME", "Temporal namespace") { |v| options.namespace = v }
          o.on("--sandbox-root DIR", "Where local sandboxes extract bundles") { |v| options.sandbox_root = v }
          o.on("--[no-]vault", "Issue a Vault run token (default: when VAULT_ADDR is set)") { |v| options.vault = v }
        end.parse!(argv.dup)
        options
      end

      sig { params(raw: String).returns(T::Hash[String, T.untyped]) }
      def parse_input(raw)
        parsed = JSON.parse(raw)
        raise ArgumentError, "--input must be a JSON object" unless parsed.is_a?(Hash)

        parsed
      end
    end
  end
end
