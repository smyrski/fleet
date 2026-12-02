# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"

module Fleet
  # The local development fleet behind `bin/dev` (README "Run fleet locally"): the services
  # of compose.dev.yaml under one compose project, and the Rails server and the brain and
  # control workers as supervised host processes.
  module Dev
    class Error < StandardError; end

    # Everything `bin/dev` derives from the environment: the compose project, the host
    # ports, which model provider the brain talks to, and the optional services. Every
    # value has a default, so a bare `bin/dev up` works; FLEET_DEV_* variables override.
    class Config < T::Struct
      extend T::Sig

      DEFAULT_PROJECT = "fleet-dev"
      LLM_MODES = %w[fake real].freeze
      # Host ports, fixed so bookmarks keep working and away from the usual defaults (other
      # projects' Postgres on 5432 and so on): name => [variable, default].
      PORTS = T.let({
        "rails" => ["FLEET_DEV_RAILS_PORT", 53_000],
        "postgres" => ["FLEET_DEV_POSTGRES_PORT", 55_432],
        "source_db" => ["FLEET_DEV_SOURCE_DB_PORT", 55_433],
        "temporal" => ["FLEET_DEV_TEMPORAL_PORT", 57_233],
        "temporal_ui" => ["FLEET_DEV_TEMPORAL_UI_PORT", 58_233],
        "sqs" => ["FLEET_DEV_SQS_PORT", 59_324],
        "fake_llm" => ["FLEET_DEV_FAKE_LLM_PORT", 58_080],
        "vault" => ["FLEET_DEV_VAULT_PORT", 58_200],
        "appa" => ["FLEET_DEV_APPA_PORT", 58_787],
        "appa_relay" => ["FLEET_DEV_APPA_RELAY_PORT", 58_788]
      }.freeze, T::Hash[String, [String, Integer]])
      # Compose services and the host ports each publishes.
      SERVICES = T.let({
        "postgres" => ["postgres"], "temporal" => %w[temporal temporal_ui], "sqs" => ["sqs"],
        "fake-llm" => ["fake_llm"], "source-db" => ["source_db"], "vault" => ["vault"], "appa" => ["appa"],
        "appa-loopback" => []
      }.freeze, T::Hash[String, T::Array[String]])
      # Every compose profile, so `down` also stops services started under one.
      PROFILES = %w[fake-llm source-db vault appa].freeze
      QUEUE = "fleet-dev-hello"

      const :root, String
      const :project, String
      const :ports, T::Hash[String, Integer]
      const :llm, String
      const :vault, T::Boolean
      const :appa, T::Boolean
      const :source_db, T::Boolean

      sig { params(env: T::Hash[String, T.nilable(String)], root: String).returns(Config) }
      def self.from_env(env, root:)
        project = env["FLEET_DEV_PROJECT"].to_s.strip
        project = DEFAULT_PROJECT if project.empty?
        raise Error, "FLEET_DEV_PROJECT #{project.inspect} must be lowercase letters, digits, - and _" \
          unless project.match?(/\A[a-z0-9][a-z0-9_-]*\z/)

        llm = env["FLEET_DEV_LLM"].to_s.strip.downcase
        llm = "fake" if llm.empty?
        raise Error, "FLEET_DEV_LLM must be fake or real, not #{llm.inspect}" unless LLM_MODES.include?(llm)

        new(root: root, project: project, ports: ports_from(env), llm: llm, vault: flag?(env, "FLEET_DEV_VAULT"),
            appa: flag?(env, "FLEET_DEV_APPA"), source_db: flag?(env, "FLEET_DEV_SOURCE_DB"))
      end

      sig { params(env: T::Hash[String, T.nilable(String)]).returns(T::Hash[String, Integer]) }
      def self.ports_from(env)
        PORTS.to_h do |name, (var, default)|
          raw = env[var].to_s.strip
          port = T.let(raw.empty? ? default : Integer(raw, 10, exception: false), T.nilable(Integer))
          raise Error, "#{var} must be a port number (1-65535), not #{raw.inspect}" unless port&.between?(1,
                                                                                                          65_535)

          [name, port]
        end
      end

      sig { params(env: T::Hash[String, T.nilable(String)], var: String).returns(T::Boolean) }
      def self.flag?(env, var)
        %w[1 true yes on].include?(env[var].to_s.strip.downcase)
      end

      sig { returns(T::Boolean) }
      def fake_llm? = llm == "fake"

      # The compose profiles this configuration starts.
      sig { returns(T::Array[String]) }
      def profiles
        { "fake-llm" => fake_llm?, "source-db" => source_db, "vault" => vault, "appa" => appa }
          .select { |_, on| on }.keys
      end

      # The compose services this configuration starts, in compose.dev.yaml order.
      sig { returns(T::Array[String]) }
      def services
        optional = { "fake-llm" => fake_llm?, "source-db" => source_db, "vault" => vault, "appa" => appa,
                     "appa-loopback" => appa }
        SERVICES.keys.select { |service| optional.fetch(service, true) }
      end

      # The host ports `up` needs free: the published ports of `services` (those not already
      # running in this project) plus the Rails server's, and the relay's with OpenAPPA.
      sig { params(services: T::Array[String]).returns(T::Hash[String, Integer]) }
      def host_ports(services = self.services)
        names = ["rails"] + services.flat_map { |s| SERVICES.fetch(s) }
        names << "appa_relay" if appa
        ports.select { |name, _| names.include?(name) } # rubocop:disable Style/HashSlice -- Sorbet: splat
      end

      sig { params(name: String).returns(String) }
      def port_variable(name) = PORTS.fetch(name).first

      sig { returns(String) }
      def work_dir = File.join(root, "tmp", "dev", project)

      sig { returns(String) }
      def log_dir = File.join(work_dir, "logs")

      sig { returns(String) }
      def secrets_path = File.join(work_dir, "secrets.json")

      sig { returns(String) }
      def bundle_root = File.join(work_dir, "bundles")

      sig { returns(String) }
      def sandbox_root = File.join(work_dir, "sandboxes")

      sig { returns(String) }
      def agents_dir = File.join(work_dir, "agents")

      sig { returns(String) }
      def model_config_path = File.join(work_dir, "model_config.yaml")

      sig { returns(String) }
      def appa_policy_path = File.join(work_dir, "appa", "appa.toml")

      sig { returns(String) }
      def compose_file = File.join(root, "compose.dev.yaml")

      sig { returns(String) }
      def database_url = "postgres://fleet:fleet@127.0.0.1:#{ports.fetch('postgres')}/fleet_dev"

      sig { returns(String) }
      def source_database_url = "postgres://source:source@127.0.0.1:#{ports.fetch('source_db')}/source"

      sig { returns(String) }
      def temporal_address = "127.0.0.1:#{ports.fetch('temporal')}"

      sig { params(name: String).returns(String) }
      def url(name) = "http://127.0.0.1:#{ports.fetch(name)}"

      sig { returns(String) }
      def gateway_url = url("rails")

      sig { returns(String) }
      def queue_url = "#{url('sqs')}/000000000000/#{QUEUE}"

      # Variables compose.dev.yaml reads.
      sig { returns(T::Hash[String, String]) }
      def compose_env
        env = PORTS.to_h { |name, (var, _)| [var, ports.fetch(name).to_s] }
        env["FLEET_DEV_PROJECT"] = project
        env["FLEET_DEV_APPA_CONFIG"] = appa_policy_path if appa
        env
      end
    end
  end
end
