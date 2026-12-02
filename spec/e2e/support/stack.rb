# typed: false
# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "net/http"
require "open3"
require_relative "appa_runtime"
require_relative "aws_emulator"
require_relative "platform_values"
require_relative "processes"
require_relative "fake_slack_server"
require_relative "irsa"
require_relative "github_app"
require_relative "tool_services"
require_relative "observability"
require_relative "chargeback"
require_relative "restarts"
require "rbconfig"
require "socket"
require "yaml"

module E2E
  ROOT = File.expand_path("../../..", __dir__)

  class Error < StandardError; end

  # Polls `block` until it returns a truthy value; integer milliseconds throughout.
  def self.wait_until(timeout_ms:, interval_ms: 250, message: "condition")
    deadline = monotonic_ms + timeout_ms
    loop do
      value = yield
      return value if value
      raise Error, "timed out after #{timeout_ms}ms waiting for #{message}" if monotonic_ms >= deadline

      sleep(Rational(interval_ms, 1000))
    end
  end

  def self.monotonic_ms
    Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond)
  end

  # A free TCP port on 127.0.0.1 for a host process or an in-process fake.
  def self.free_port
    server = TCPServer.new("127.0.0.1", 0)
    server.addr[1]
  ensure
    server&.close
  end

  # The whole end-to-end environment for one checkout (docs/e2e.md):
  #
  # 1. `podman compose` brings up compose.e2e.yaml under a per-checkout project name, with
  #    ephemeral host ports that are discovered afterwards.
  # 2. Migrations run against the Postgres container (Rails env `e2e`).
  # 3. The real processes start: `bin/rails server`, `bin/fleet-brain`, `bin/fleet-control`
  #    (which spawns `bin/fleet-sandbox` per run). Nothing is stubbed in-process; the only
  #    fake is the model provider, reached through RubyLLM's API base settings.
  #
  # Environment knobs: FLEET_E2E_KEEP=1 leaves the containers up after the suite (the next
  # run reuses them), FLEET_E2E_VAULT=1 also starts dev Vault and hands it to the control
  # worker, FLEET_E2E_APPA=1 also starts the real OpenAPPA runtime (loaded with the e2e-appa
  # agent's policy) and points every sandbox's hook client at it, FLEET_E2E_AWS_EMULATOR=1
  # also starts the Floci AWS emulator (aws_emulator.rb), FLEET_E2E_PROJECT overrides the
  # compose project, FLEET_E2E_*_PORT pin host ports.
  class Stack
    include AppaRuntime
    include AwsEmulator
    include PlatformValues
    include Restarts

    SERVICES = { "postgres" => 5432, "source-db" => 5432, "temporal" => 7233, "fake-llm" => 8080, "sqs" => 9324 }.freeze
    # One secret per source (`e2e-<source>`), plus e2e-pagerduty's own subscription secret.
    WEBHOOK_SECRETS = %w[alertmanager grafana generic api database queue appa pagerduty]
                      .to_h { |s| [s, "e2e-#{s}"] }.merge("pagerduty:e2e/e2e-pagerduty" => "e2e-pagerduty-own").freeze
    # Feature settings for the shared processes, merged last into `process_env`. Every spec
    # file shares one stack, so pick values that suit the whole suite.
    FEATURE_ENV = {
      # The reaper closes runs pending this long whose workflow is gone (spec/e2e/reaper_spec.rb
      # backdates its runs by an hour). Longer than any spec's run, so a run still pending
      # because it is slow is never probed mid-start.
      "FLEET_REAPER_PENDING_GRACE_MS" => "120000",
      # The control worker's canary sweep (spec/e2e/canary_rollout_spec.rb) runs every two
      # seconds instead of every minute.
      "FLEET_ROLLOUT_SWEEP_SECONDS" => "2",
      # Queue consumers (spec/e2e/queue_trigger_spec.rb) are on, and pick up a newly deployed
      # queue trigger within two seconds instead of a minute.
      "FLEET_QUEUE_TRIGGER_SECRET" => WEBHOOK_SECRETS.fetch("queue"), "FLEET_QUEUE_SYNC_SECONDS" => "2"
    }.freeze
    # The web UI runs in OIDC-proxy mode; specs act as the proxy by sending this secret.
    UI_PROXY_SECRET = "e2e-ui-proxy"
    # Platform aliases (lib/fleet/model_config.yaml) with the Anthropic entries remapped to
    # models the bundled RubyLLM registry knows offline. The fallback chains keep the
    # platform's shape (OpenAI, Triton), which spec/e2e/model_routing_spec.rb exercises.
    # Written to <work_dir>/model_config.yaml for FLEET_MODEL_CONFIG.
    MODEL_ALIASES = { "default-smart" => ["anthropic/claude-sonnet-4-5", "openai/gpt-5"],
                      "default-fast" => ["anthropic/claude-haiku-4-5", "openai/gpt-5-mini"],
                      "default-cheap" => ["anthropic/claude-haiku-4-5", "triton/llama-3-3-70b-instruct"],
                      "long-context" => ["anthropic/claude-sonnet-4-5", "openai/gpt-4.1"] }.freeze
    # The gateway's platform daily cap (design §13). High enough that no ordinary spec gets
    # near it; spec/e2e/quotas_spec.rb fills the ledger up to it to exercise the cap.
    PLATFORM_DAILY_USD = 10_000
    BOOT_TIMEOUT_MS = 180_000
    # Slack is on in the stack: the gateway verifies requests with this signing secret, and
    # both the gateway and the control worker call the in-process fake Slack Web API.
    SLACK_SIGNING_SECRET = "e2e-slack-signing-secret"
    SLACK_BOT_TOKEN = "xoxb-e2e-not-a-token"

    def self.instance
      @instance ||= new
    end

    attr_reader :project, :work_dir, :ports, :rails_port, :fake_slack_port, :fake_sts_port

    def initialize(root: ROOT, env: ENV.to_h)
      @root = root
      @env = env
      @project = env["FLEET_E2E_PROJECT"] || "fleet-e2e-#{Digest::SHA256.hexdigest(root)[0, 10]}"
      @work_dir = File.join(root, "tmp", "e2e", @project)
      @ports = {}
      @processes = nil
      @rails_port = Integer(env["FLEET_E2E_RAILS_PORT"] || E2E.free_port)
      @fake_slack_port = Integer(env["FLEET_E2E_FAKE_SLACK_PORT"] || E2E.free_port)
      @fake_sts_port = Integer(env["FLEET_E2E_FAKE_STS_PORT"] || E2E.free_port)
    end

    def keep? = @env["FLEET_E2E_KEEP"] == "1"
    def vault? = @env["FLEET_E2E_VAULT"] == "1"
    def log_dir = File.join(@work_dir, "logs")
    def sandbox_root = File.join(@work_dir, "sandboxes")
    def bundle_root = File.join(@work_dir, "bundles")
    def database_url = "postgres://fleet:fleet@127.0.0.1:#{@ports.fetch('postgres')}/fleet_e2e"
    def source_database_url = "postgres://source:source@127.0.0.1:#{@ports.fetch('source-db')}/source"
    def temporal_address = "127.0.0.1:#{@ports.fetch('temporal')}"
    def fake_llm_url = "http://127.0.0.1:#{@ports.fetch('fake-llm')}"
    def gateway_url = "http://127.0.0.1:#{@rails_port}"
    def fake_slack_url = "http://127.0.0.1:#{@fake_slack_port}"
    def fake_sts_url = "http://127.0.0.1:#{@fake_sts_port}"
    def vault_url = vault? ? "http://127.0.0.1:#{@ports.fetch('vault')}" : nil

    def up!
      FileUtils.mkdir_p([log_dir, sandbox_root, bundle_root])
      log("compose project #{@project}")
      prepare_appa if appa?
      compose("up", "-d")
      # A kept stack (FLEET_E2E_KEEP=1) may be running older fake-LLM code; it is mounted, so a
      # restart picks up edits to lib/fleet/testing.
      compose("restart", "fake-llm") if keep?
      discover_ports
      wait_for_containers
      write_model_config
      write_platform_values
      migrate
      @fake_slack = FakeSlackServer.start(port: @fake_slack_port, log_path: File.join(log_dir, "fake-slack.log"))
      @fake_sts = IRSA.start(self)
      @fake_github = GithubApp.start(self)
      @tool_upstreams = ToolServices.start(self)
      start_processes
      write_env_file
      log("stack ready: gateway #{gateway_url}, temporal #{temporal_address}, fake LLM #{fake_llm_url}, " \
          "fake Slack #{fake_slack_url}, fake STS #{fake_sts_url}")
      self
    end

    def down!
      return if @down

      @down = true
      @processes&.stop_all
      [@fake_slack, @fake_sts, @fake_github, *Array(@tool_upstreams)].each { |server| server&.stop }
      Processes.kill_sandboxes(sandbox_root)
      if keep?
        log("FLEET_E2E_KEEP=1: leaving compose project #{@project} up (env in #{env_file})")
      else
        compose("down", "-v", "--remove-orphans")
      end
    end

    # Environment shared by the Rails server and the workers: everything points at this
    # checkout's containers, and the model providers point at the fake LLM.
    def process_env # rubocop:disable Metrics/AbcSize -- a flat list of settings
      {
        "RAILS_ENV" => "e2e", "DATABASE_URL" => database_url, "SECRET_KEY_BASE" => "e2e-only-not-a-secret-" * 4,
        "TEMPORAL_ADDRESS" => temporal_address, "TEMPORAL_NAMESPACE" => "default",
        "FLEET_BOOT_FILE" => File.join(@root, "config", "environment.rb"),
        "ANTHROPIC_API_KEY" => "fake-e2e-key", "ANTHROPIC_API_BASE" => fake_llm_url,
        "OPENAI_API_KEY" => "fake-e2e-key", "OPENAI_API_BASE" => "#{fake_llm_url}/v1",
        **IRSA.env(self), "BEDROCK_API_BASE" => fake_llm_url,
        "FLEET_MODEL_REGISTRY_PATH" => File.join(@work_dir, "models.json"),
        "FLEET_MODEL_CONFIG" => model_config_path, "FLEET_TRITON_BASE_URL" => "#{fake_llm_url}/v1",
        "FLEET_GATEWAY_URL" => gateway_url, "FLEET_DATABASE_TRIGGER_SECRET" => WEBHOOK_SECRETS.fetch("database"),
        "FLEET_WEBHOOK_SECRETS" => JSON.generate(WEBHOOK_SECRETS), "FLEET_BUNDLE_ROOT" => bundle_root,
        "FLEET_PLATFORM_DAILY_USD" => PLATFORM_DAILY_USD.to_s, **ToolServices.env(gateway_url),
        "FLEET_SANDBOX_MODE" => "local", "FLEET_SANDBOX_ROOT" => sandbox_root, "FLEET_SANDBOX_READY_TIMEOUT" => "60",
        "FLEET_SCRIPTS_PORT" => E2E.free_port.to_s, "FLEET_SCRATCH_DIR" => File.join(@work_dir, "scratch"),
        "FLEET_UI_AUTH" => "oidc", "FLEET_UI_PROXY_SECRET" => UI_PROXY_SECRET,
        "SLACK_SIGNING_SECRET" => SLACK_SIGNING_SECRET, "SLACK_BOT_TOKEN" => SLACK_BOT_TOKEN,
        "SLACK_API_URL" => "#{fake_slack_url}/api",
        "VAULT_ADDR" => vault_url, "VAULT_TOKEN" => vault? ? "root" : nil, "LOG_LEVEL" => "info",
        "RUBYOPT" => [@env["RUBYOPT"], "-r#{File.join(__dir__, 'sync_output.rb')}"].compact.join(" ")
      }.merge(FEATURE_ENV)
    end

    def env_file = File.join(@work_dir, "stack.env")

    def log_tail(lines: 60)
      Dir.glob(File.join(log_dir, "*.log")).map do |path|
        tail = File.readlines(path).last(lines).join
        "==> #{path} <==\n#{tail}"
      end.join("\n")
    end

    private

    def compose(*args)
      profiles = { "vault" => vault?, "appa" => appa?, "aws-emulator" => aws_emulator? }
                 .select { |_, on| on }.keys.flat_map { |p| ["--profile", p] }
      cmd = ["podman", "compose", "-p", @project, "-f", File.join(@root, "compose.e2e.yaml"), *profiles, *args]
      env = { "PODMAN_COMPOSE_WARNING_LOGS" => "false", "FLEET_E2E_PROJECT" => @project, **appa_compose_env }
      out, status = Open3.capture2e(env, *cmd, chdir: @root)
      File.write(File.join(log_dir, "compose.out"), "$ #{cmd.join(' ')}\n#{out}\n", mode: "a")
      raise Error, "#{cmd.join(' ')} failed:\n#{out}" unless status.success?

      out
    end

    def discover_ports
      compose_services.each do |service, port|
        out = E2E.wait_until(timeout_ms: 30_000, message: "a published port for #{service}") do
          # docker-compose prints "127.0.0.1:41234", podman-compose just "41234".
          compose("port", service, port.to_s)[/(\d+)\s*\z/, 1]
        rescue Error
          nil
        end
        @ports[service] = Integer(out)
      end
    end

    def wait_for_containers
      %w[postgres source-db sqs].each { |service| wait_for_tcp(service) }
      wait_for_postgres(database_url, "postgres")
      wait_for_postgres(source_database_url, "source-db")
      E2E.wait_until(timeout_ms: BOOT_TIMEOUT_MS, message: "Temporal at #{temporal_address}") do
        Temporalio::Client.connect(temporal_address, "default")
      rescue StandardError
        nil
      end
      E2E.wait_until(timeout_ms: BOOT_TIMEOUT_MS, message: "the fake LLM at #{fake_llm_url}") do
        Net::HTTP.get_response(URI("#{fake_llm_url}/_fake/health")).is_a?(Net::HTTPSuccess)
      rescue StandardError
        false
      end
      wait_for_tcp("vault") if vault?
      wait_for_appa if appa?
      wait_for_aws_emulator if aws_emulator?
    end

    def wait_for_tcp(service)
      E2E.wait_until(timeout_ms: BOOT_TIMEOUT_MS, message: "#{service} on port #{@ports[service]}") do
        TCPSocket.new("127.0.0.1", @ports.fetch(service)).close || true
      rescue SystemCallError
        false
      end
    end

    # The port opens before initdb finishes, so wait for a real query.
    def wait_for_postgres(url, service)
      require "pg"
      E2E.wait_until(timeout_ms: BOOT_TIMEOUT_MS, message: "#{service} to accept queries") do
        conn = PG.connect(url)
        conn.exec("SELECT 1")
        conn.close
        true
      rescue PG::Error
        false
      end
    end

    def migrate
      processes.run!("migrate", RbConfig.ruby, "bin/rails", "db:migrate")
    end

    def start_processes
      processes.spawn("rails", RbConfig.ruby, "bin/rails", "server", "-b", "127.0.0.1", "-p", @rails_port.to_s,
                      "-P", File.join(@work_dir, "server.pid"))
      processes.spawn("brain", RbConfig.ruby, "bin/fleet-brain")
      processes.spawn("control", RbConfig.ruby, "bin/fleet-control")
      processes.wait_for_log("brain", /brain worker polling/, timeout_ms: BOOT_TIMEOUT_MS)
      processes.wait_for_log("control", /fleet-control polling/, timeout_ms: BOOT_TIMEOUT_MS)
      wait_for_rails
    end

    def processes
      @processes ||= Processes.new(env: base_env, root: @root, log_dir: log_dir)
    end

    def base_env = @base_env ||= process_env.merge(appa_env, platform_values_env, GithubApp.env, fakes_env)

    def model_config_path = File.join(@work_dir, "model_config.yaml")

    def write_model_config
      config = YAML.safe_load_file(File.join(@root, "lib", "fleet", "model_config.yaml"))
      config["prices"] = config.fetch("prices", {}).merge(MODEL_PRICES)
      File.write(model_config_path, YAML.dump(config.merge("aliases" => MODEL_ALIASES.transform_values(&:dup))))
    end

    def write_env_file
      env = base_env.compact.merge("FLEET_E2E_GATEWAY_URL" => gateway_url, "FLEET_E2E_FAKE_LLM_URL" => fake_llm_url,
                                   "FLEET_E2E_FAKE_SLACK_URL" => fake_slack_url,
                                   "FLEET_E2E_SOURCE_DATABASE_URL" => source_database_url)
      File.write(env_file, env.map { |k, v| "export #{k}=#{v.to_s.inspect}" }.join("\n") << "\n")
    end

    def log(message)
      warn("[e2e] #{message}")
    end
  end

  # Price table entries Stack adds to the generated model config, so specs do not depend on
  # the live models.dev prices the brain's registry refresh may fetch. Micro-USD per Mtok:
  # Bedrock's US inference profile for Claude Haiku 4.5 (spec/e2e/prompt_caching_spec.rb).
  MODEL_PRICES = {
    "bedrock/us.anthropic.claude-haiku-4-5-20251001-v1:0" =>
      { "input" => 1_100_000, "output" => 5_500_000, "cached_input" => 110_000, "cache_creation" => 1_375_000 }
  }.freeze
end
