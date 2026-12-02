# typed: false
# frozen_string_literal: true

require "fileutils"
require "net/http"

module E2E
  # The real OpenAPPA runtime in the stack (FLEET_E2E_APPA=1; compose profile `appa`):
  # the pinned v0.38.1 image, loaded with the e2e-appa agent's generated policy, and its
  # `appa-loopback` sidecar, which forwards the runtime's 127.0.0.1:18788 (the authority
  # binding in policies/appa/platform.toml) to the relay a local sandbox serves on the host.
  # Mixed into Stack; it reads Stack's @env, @work_dir, @ports and its compose helper.
  module AppaRuntime
    # The agent whose generated policy the shared runtime loads.
    APPA_AGENT = File.expand_path("../fixtures/appa_runtime/agents/e2e-appa", __dir__)
    APPA_PORT = 18_787

    def appa? = @env["FLEET_E2E_APPA"] == "1"
    def appa_url = appa? ? "http://127.0.0.1:#{@ports.fetch('appa')}" : nil
    def appa_policy_path = File.join(@work_dir, "appa", "appa.toml")

    # Stops the runtime and its sidecar (the sidecar shares the runtime's network
    # namespace, so it follows it), for a spec that needs the runtime unreachable.
    def appa_stop! = compose("stop", "appa-loopback", "appa")

    def appa_start!
      compose("start", "appa")
      compose("start", "appa-loopback")
      wait_for_appa
    end

    private

    # The compose services whose published ports the stack discovers, by container port.
    def compose_services
      services = vault? ? Stack::SERVICES.merge("vault" => 8200) : Stack::SERVICES
      services = services.merge(AwsEmulator::SERVICE => AwsEmulator::PORT) if aws_emulator?
      appa? ? services.merge("appa" => APPA_PORT) : services
    end

    # The policy the runtime loads; a kept runtime would be recreated (new ports), which its
    # network-namespace sidecar blocks, so both start afresh.
    def prepare_appa
      write_appa_policy
      compose("rm", "-s", "-f", "appa-loopback", "appa") if keep?
    end

    # Where a local sandbox serves its authority relay on the host, and the runtime's host
    # port: pinned rather than ephemeral, since appa_runtime_spec.rb restarts the runtime
    # and the workers keep the URL they started with.
    def appa_ports
      @appa_ports ||= { relay: Integer(@env["FLEET_E2E_APPA_RELAY_PORT"] || E2E.free_port),
                        runtime: Integer(@env["FLEET_E2E_APPA_PORT"] || E2E.free_port) }
    end

    def appa_compose_env
      env = { "FLEET_E2E_APPA_RELAY_PORT" => appa_ports[:relay].to_s,
              "FLEET_E2E_APPA_PORT" => appa_ports[:runtime].to_s }
      env["FLEET_E2E_APPA_CONFIG"] = appa_policy_path if appa?
      env
    end

    # For the workers: control signs each sandbox's authority token with the gateway's `appa`
    # secret; every sandbox's hook client uses the runtime; a sandbox whose plan names an
    # authority serves the relay on the relay port (on Linux on every interface, since
    # host.containers.internal is the host's own address there, not its loopback).
    def appa_env
      { "FLEET_APPA_AUTHORITY_SECRET" => Stack::WEBHOOK_SECRETS.fetch("appa"), "APPA_RUNTIME_URL" => appa_url,
        "FLEET_APPA_RELAY_PORT" => appa_ports[:relay].to_s,
        "FLEET_APPA_RELAY_HOST" => RUBY_PLATFORM.include?("linux") ? "0.0.0.0" : "127.0.0.1" }
    end

    def wait_for_appa
      E2E.wait_until(timeout_ms: Stack::BOOT_TIMEOUT_MS, message: "the OpenAPPA runtime at #{appa_url}") do
        Net::HTTP.get_response(URI("#{appa_url}/health")).is_a?(Net::HTTPSuccess)
      rescue StandardError
        false
      end
    end

    # The e2e-appa agent's appa.toml, built the way the controller builds it. The catalog
    # URL does not reach the policy, so the fixture as committed is enough.
    def write_appa_policy
      require "fleet/controller"
      catalog = Fleet::Controller::Catalog.load(Fleet::Controller::Catalog.detect_root(APPA_AGENT))
      result = Fleet::Controller::Bundle.build(APPA_AGENT, catalog, out_dir: File.join(@work_dir, "appa", "bundle"))
      FileUtils.mkdir_p(File.dirname(appa_policy_path))
      File.write(appa_policy_path, result.appa_toml)
    end
  end
end
