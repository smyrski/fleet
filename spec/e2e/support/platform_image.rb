# typed: false
# frozen_string_literal: true

require "json"
require "open3"
require "fileutils"
require "net/http"
require "pg"
require "temporalio/api"
require "temporalio/client"

module E2E
  # The platform image (deploy/images/platform/Containerfile) running the platform's roles
  # as containers beside the e2e stack (spec/e2e/platform_image_spec.rb, docs/e2e.md
  # "Platform image"). Opt-in with FLEET_E2E_IMAGE=1, because the first build takes minutes.
  #
  # `up!` builds the image with `rake image:build`, then runs it exactly as the chart does:
  # the migrate job and the three long-running roles, each with `--read-only`, a tmpfs at
  # /tmp and the image's own non-root user. They join the compose network and reach Postgres,
  # Temporal and the fake LLM by service name. So that the host processes of the shared
  # stack never pick up their work (or the other way round), they use their own database
  # (`fleet_image`, created on the compose Postgres and migrated by the image) and their own
  # Temporal namespace (`fleet-image`). Control runs sandboxes in local mode, as child
  # processes inside its container; bundles are built on the host into a directory mounted
  # read-only at the same path in every container, so their file:// URIs resolve.
  class PlatformImage
    IMAGE = "localhost/fleet/platform:e2e"
    DATABASE = "fleet_image"
    NAMESPACE = "fleet-image"
    ROLES = %w[gateway brain control].freeze
    HEALTH_PORT = 8081
    SECRET_KEY_BASE = "e2e-image-only-not-a-secret-" * 3
    BUILD_TIMEOUT_MS = 900_000
    BOOT_TIMEOUT_MS = 180_000

    attr_reader :ports

    def self.enabled?(env = ENV) = env["FLEET_E2E_IMAGE"] == "1"

    class << self
      attr_reader :current

      # Brings the image's containers up once for the spec file (its before(:all)); on a
      # failure prints their logs and removes them before re-raising.
      def start!(stack)
        image = new(stack)
        image.up!
        @current = image
      rescue StandardError
        warn image&.logs
        image&.down!
        raise
      end

      def stop!
        @current&.down!
        @current = nil
      end
    end

    def initialize(stack)
      @stack = stack
      @ports = {}
    end

    def network = "#{@stack.project}_default"
    def container(role) = "#{@stack.project}-image-#{role}"
    def bundle_root = File.join(@stack.work_dir, "image-bundles")
    def log_dir = @stack.log_dir
    def gateway_url = "http://127.0.0.1:#{@ports.fetch('gateway')}"
    def health_url(role) = "http://127.0.0.1:#{@ports.fetch(role)}/healthz"
    def database_url = @stack.database_url.sub(%r{/[^/]+\z}, "/#{DATABASE}")

    def up!
      FileUtils.mkdir_p(bundle_root)
      down!
      build!
      create_database
      create_namespace
      migrate!
      ROLES.each { |role| start(role) }
      wait_healthy
      self
    end

    def down!
      ROLES.each { |role| podman("rm", "-f", "--ignore", container(role)) }
    end

    # `bin/rake image:build`: the same task an operator runs, tagged for the suite.
    def build!
      env = { "IMAGE" => IMAGE, "RAILS_ENV" => nil, "DATABASE_URL" => nil, "RUBYOPT" => nil }
      out, status = Open3.capture2e(env, RbConfig.ruby, "bin/rake", "image:build", chdir: ROOT)
      File.write(File.join(log_dir, "image-build.log"), out)
      raise Error, "rake image:build failed:\n#{out.lines.last(40).join}" unless status.success?
    end

    # The migrate job: `bin/rails db:migrate` from the image, read-only root and all.
    def migrate!
      out = podman("run", "--rm", *hardening, "--network", network, *env_flags(common_env), IMAGE,
                   "bin/rails", "db:migrate")
      File.write(File.join(log_dir, "image-migrate.log"), out)
      out
    end

    # Runs `args` in the role's container (`podman exec`); returns [output, status].
    def run_in(role, *)
      Open3.capture2e("podman", "exec", container(role), *)
    end

    def inspect_container(role) = JSON.parse(podman("inspect", container(role))).first
    def inspect_image = JSON.parse(podman("image", "inspect", IMAGE)).first

    def logs
      ROLES.map do |role|
        out, = Open3.capture2e("podman", "logs", "--tail", "60", container(role))
        "==> image #{role} <==\n#{out}"
      end.join("\n")
    end

    # Points ActiveRecord at the image's database for the block, so the e2e helpers (`store`,
    # `transcript`, `costs`, `wait_for_run`) read what the containers wrote, then back at the
    # stack's database.
    def with_registry
      previous = ActiveRecord::Base.connection_db_config
      ActiveRecord::Base.establish_connection(database_url)
      yield
    ensure
      ActiveRecord::Base.establish_connection(previous)
    end

    private

    # What the chart's pod security context gives every role.
    def hardening
      ["--read-only", "--tmpfs", "/tmp:rw,size=256m,mode=1777", "--security-opt", "no-new-privileges",
       "--cap-drop", "ALL"]
    end

    def start(role)
      command = { "gateway" => %w[bin/rails server -b 0.0.0.0 -p 3000], "brain" => %w[bin/fleet-brain],
                  "control" => %w[bin/fleet-control] }.fetch(role)
      port = role == "gateway" ? 3000 : HEALTH_PORT
      podman("run", "-d", "--name", container(role), *hardening, "--network", network,
             "--publish", "127.0.0.1::#{port}", "--volume", "#{bundle_root}:#{bundle_root}:ro",
             "--volume", "#{@stack.work_dir}/model_config.yaml:/etc/fleet/model_config.yaml:ro",
             *env_flags(common_env.merge(role_env(role))), IMAGE, *command)
      @ports[role] = Integer(podman("port", container(role), port.to_s)[/(\d+)\s*\z/, 1])
    end

    def common_env
      { "DATABASE_URL" => "postgres://fleet:fleet@postgres:5432/#{DATABASE}", "SECRET_KEY_BASE" => SECRET_KEY_BASE,
        "TEMPORAL_ADDRESS" => "temporal:7233", "TEMPORAL_NAMESPACE" => NAMESPACE, "LOG_LEVEL" => "info" }
    end

    def role_env(role)
      case role
      when "gateway"
        { "FLEET_WEBHOOK_SECRETS" => JSON.generate(Stack::WEBHOOK_SECRETS), "FLEET_BUNDLE_ROOT" => bundle_root }
      when "brain"
        fake = "http://fake-llm:8080"
        { "ANTHROPIC_API_KEY" => "fake-e2e-key", "ANTHROPIC_API_BASE" => fake, "OPENAI_API_KEY" => "fake-e2e-key",
          "OPENAI_API_BASE" => "#{fake}/v1", "FLEET_MODEL_CONFIG" => "/etc/fleet/model_config.yaml",
          "FLEET_BUNDLE_ROOT" => bundle_root }
      else
        { "FLEET_SANDBOX_MODE" => "local", "FLEET_SANDBOX_READY_TIMEOUT" => "60",
          "FLEET_GATEWAY_URL" => "http://#{container('gateway')}:3000", "FLEET_BUNDLE_ROOT" => bundle_root }
      end
    end

    def env_flags(env) = env.flat_map { |k, v| ["--env", "#{k}=#{v}"] }

    def create_database
      conn = PG.connect(@stack.database_url)
      conn.exec("DROP DATABASE IF EXISTS #{DATABASE} WITH (FORCE)")
      conn.exec("CREATE DATABASE #{DATABASE}")
    ensure
      conn&.close
    end

    # Registers the namespace on the dev server and waits until it can be described (a
    # worker refuses to start on a namespace the frontend does not know yet).
    def create_namespace
      client = Temporalio::Client.connect(@stack.temporal_address, NAMESPACE)
      begin
        client.workflow_service.register_namespace(
          Temporalio::Api::WorkflowService::V1::RegisterNamespaceRequest.new(
            namespace: NAMESPACE, workflow_execution_retention_period: Google::Protobuf::Duration.new(seconds: 86_400)
          )
        )
      rescue Temporalio::Error::RPCError => e
        raise unless e.code == Temporalio::Error::RPCError::Code::ALREADY_EXISTS
      end
      E2E.wait_until(timeout_ms: 30_000, message: "namespace #{NAMESPACE}") do
        client.workflow_service.describe_namespace(
          Temporalio::Api::WorkflowService::V1::DescribeNamespaceRequest.new(namespace: NAMESPACE)
        )
      rescue Temporalio::Error::RPCError
        nil
      end
    end

    def wait_healthy
      ROLES.each do |role|
        E2E.wait_until(timeout_ms: BOOT_TIMEOUT_MS, message: "the image's #{role} at #{health_url(role)}") do
          state = inspect_container(role).dig("State", "Status")
          raise Error, "image #{role} exited (#{state}):\n#{logs}" unless state == "running"

          Net::HTTP.get_response(URI(health_url(role))).is_a?(Net::HTTPSuccess)
        rescue SystemCallError, EOFError, Net::ReadTimeout
          false
        end
      end
    end

    def podman(*args)
      out, status = Open3.capture2e("podman", *args)
      raise Error, "podman #{args.join(' ')} failed:\n#{out}" unless status.success?

      out
    end
  end
end
