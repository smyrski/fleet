# typed: strict
# frozen_string_literal: true

require "fileutils"
require "json"
require "yaml"
require "sorbet-runtime"
require "fleet/dev/config"
require "fleet/dev/secrets"

module Fleet
  module Dev
    # The environment of each local process (deploy/platform/README.md is the reference),
    # pointing everything at the dev compose project: Rails `development` on the dev
    # Postgres, local sandboxes, the UI behind the generated password, and the model
    # providers either at the fake LLM or at the keys in `.env`.
    class Environment
      extend T::Sig

      Env = T.type_alias { T::Hash[String, T.nilable(String)] }

      # Variables a real provider may need, read from `.env` (or the shell) with
      # FLEET_DEV_LLM=real and handed to the brain only. Values are never printed.
      PROVIDER_KEYS = %w[
        ANTHROPIC_API_KEY ANTHROPIC_API_BASE OPENAI_API_KEY OPENAI_API_BASE GEMINI_API_KEY GEMINI_API_BASE
        AWS_REGION AWS_DEFAULT_REGION AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_PROFILE
        BEDROCK_API_BASE FLEET_TRITON_BASE_URL
      ].freeze
      # At least one of these must be set for a real provider.
      CREDENTIAL_KEYS = %w[ANTHROPIC_API_KEY OPENAI_API_KEY GEMINI_API_KEY AWS_ACCESS_KEY_ID AWS_PROFILE].freeze
      # The platform's aliases remapped for the fake LLM: models the bundled RubyLLM registry
      # knows offline, as the e2e suite does (spec/e2e/support/stack.rb).
      FAKE_ALIASES = T.let({
        "default-smart" => ["anthropic/claude-sonnet-4-5"], "default-fast" => ["anthropic/claude-haiku-4-5"],
        "default-cheap" => ["anthropic/claude-haiku-4-5"], "long-context" => ["anthropic/claude-sonnet-4-5"]
      }.freeze, T::Hash[String, T::Array[String]])
      # Control reads SQS on ElasticMQ, which checks no signature; these keep the developer's
      # own AWS identity out of it.
      CONTROL_AWS = T.let({
        "AWS_ACCESS_KEY_ID" => "fleet-dev", "AWS_SECRET_ACCESS_KEY" => "fleet-dev", "AWS_SESSION_TOKEN" => nil,
        "AWS_REGION" => "us-east-1", "AWS_PROFILE" => nil, "AWS_ROLE_ARN" => nil, "AWS_WEB_IDENTITY_TOKEN_FILE" => nil,
        "AWS_CONTAINER_CREDENTIALS_FULL_URI" => nil, "AWS_CONTAINER_CREDENTIALS_RELATIVE_URI" => nil
      }.freeze, Env)

      sig do
        params(config: Config, secrets: Secrets, providers: T::Hash[String, String], platform: String).void
      end
      def initialize(config, secrets, providers: {}, platform: RUBY_PLATFORM)
        @config = config
        @secrets = secrets
        @providers = providers
        @platform = platform
      end

      # The provider variables for FLEET_DEV_LLM=real: the shell's values win over `.env`'s
      # (dotenv's rule). Raises when none of them is a credential.
      sig { params(dotenv: T::Hash[String, String], shell: Env).returns(T::Hash[String, String]) }
      def self.providers(dotenv:, shell:)
        found = PROVIDER_KEYS.to_h { |k| [k, shell[k].to_s.empty? ? dotenv[k].to_s : shell[k].to_s] }
                             .reject { |_, v| v.empty? }
        return found if CREDENTIAL_KEYS.any? { |k| found.key?(k) }

        raise Error, "FLEET_DEV_LLM=real needs a provider key: set one of #{CREDENTIAL_KEYS.join(', ')} in .env " \
                     "(see .env.example), or use FLEET_DEV_LLM=fake"
      end

      # Shared by every process, and by the one-off Rails tasks (db:prepare, dev:seed).
      sig { returns(Env) }
      def common
        {
          "RAILS_ENV" => "development", "DATABASE_URL" => @config.database_url,
          "SECRET_KEY_BASE" => @secrets.secret_key_base,
          "TEMPORAL_ADDRESS" => @config.temporal_address, "TEMPORAL_NAMESPACE" => "default",
          "FLEET_BOOT_FILE" => File.join(@config.root, "config", "environment.rb"),
          "FLEET_GATEWAY_URL" => @config.gateway_url,
          # The platform tool service mounts (ADR-0011) are this Rails server's; no Loki runs locally.
          "FLEET_PLATFORM_MCP_URL" => "#{@config.gateway_url}/mcp",
          "FLEET_WEBHOOK_SECRETS" => JSON.generate(@secrets.webhooks),
          "FLEET_DATABASE_TRIGGER_SECRET" => @secrets.webhook("database"),
          "FLEET_QUEUE_TRIGGER_SECRET" => @secrets.webhook("queue"), "FLEET_QUEUE_SYNC_SECONDS" => "5",
          "FLEET_BUNDLE_ROOT" => @config.bundle_root, "FLEET_MODEL_CONFIG" => model_config,
          "FLEET_MODEL_REGISTRY_PATH" => File.join(@config.work_dir, "models.json"),
          "FLEET_SANDBOX_MODE" => "local", "FLEET_SANDBOX_ROOT" => @config.sandbox_root,
          "FLEET_SANDBOX_READY_TIMEOUT" => "60", "FLEET_SCRATCH_DIR" => File.join(@config.work_dir, "scratch"),
          "FLEET_UI_AUTH" => "password", "FLEET_UI_PASSWORD" => @secrets.ui_password,
          "FLEET_APPA_AUTHORITY_SECRET" => @secrets.webhook("appa"),
          "VAULT_ADDR" => @config.vault ? @config.url("vault") : nil, "VAULT_TOKEN" => @config.vault ? "root" : nil,
          "LOG_LEVEL" => "info", "BUNDLE_GEMFILE" => File.join(@config.root, "Gemfile"),
          "RUBYOPT" => "-rbundler/setup -r#{File.join(@config.root, 'lib', 'fleet', 'dev', 'sync_output.rb')}",
          **dev_env
        }
      end

      # One supervised process's environment: `rails`, `brain` or `control`.
      sig { params(name: String).returns(Env) }
      def for(name)
        case name
        when "brain" then common.merge(worker, brain)
        when "control" then common.merge(worker, CONTROL_AWS, appa)
        else common
        end
      end

      # The generated model config for the fake LLM (written by `write_model_config`), or
      # the platform's own.
      sig { returns(String) }
      def model_config
        return @config.model_config_path if @config.fake_llm?

        File.join(@config.root, "lib", "fleet", "model_config.yaml")
      end

      sig { void }
      def write_model_config
        return unless @config.fake_llm?

        platform = YAML.safe_load_file(File.join(@config.root, "lib", "fleet", "model_config.yaml"))
        FileUtils.mkdir_p(File.dirname(@config.model_config_path))
        File.write(@config.model_config_path,
                   YAML.dump(platform.merge("aliases" => FAKE_ALIASES.transform_values(&:dup))))
      end

      private

      # The FLEET_DEV_* settings, so `bin/rails dev:seed` sees the same Config.
      sig { returns(Env) }
      def dev_env
        @config.compose_env.merge("FLEET_DEV_LLM" => @config.llm, "FLEET_DEV_VAULT" => flag(@config.vault),
                                  "FLEET_DEV_APPA" => flag(@config.appa),
                                  "FLEET_DEV_SOURCE_DB" => flag(@config.source_db))
      end

      sig { params(value: T::Boolean).returns(String) }
      def flag(value) = value ? "1" : "0"

      # The workers serve activities from many threads and never reload code, so they load
      # everything at boot as in production (config/environments/development.rb).
      sig { returns(Env) }
      def worker = { "FLEET_EAGER_LOAD" => "1" }

      sig { returns(Env) }
      def brain
        return @providers unless @config.fake_llm?

        fake = @config.url("fake_llm")
        { "ANTHROPIC_API_KEY" => "fake-dev-key", "ANTHROPIC_API_BASE" => fake, "OPENAI_API_KEY" => "fake-dev-key",
          "OPENAI_API_BASE" => "#{fake}/v1", "FLEET_TRITON_BASE_URL" => "#{fake}/v1" }
      end

      sig { returns(Env) }
      def appa
        return {} unless @config.appa

        { "APPA_RUNTIME_URL" => @config.url("appa"), "FLEET_APPA_RELAY_PORT" => @config.ports.fetch("appa_relay").to_s,
          "FLEET_APPA_RELAY_HOST" => @platform.include?("linux") ? "0.0.0.0" : "127.0.0.1" }
      end
    end
  end
end
