# typed: false
# frozen_string_literal: true

require "tmpdir"
require "fleet/control/config"

RSpec.describe Fleet::Control::Config do
  describe ".from_env" do
    it "applies defaults when the environment and values file are empty" do
      config = described_class.from_env({}, values_path: "/nonexistent/values.yaml")
      expect(config.sandbox_mode).to eq("local")
      expect(config.temporal_address).to eq("localhost:7233")
      expect(config.vault?).to be(false)
      expect(config.strong_runtime_class).to be_nil
      expect(config.env_passthrough).to eq(described_class::DEFAULT_PASSTHROUGH)
      expect(config.kube_namespace).to eq("fleet-sandboxes")
      expect(config.reaper_grace_seconds).to eq(600)
      expect(config.reaper_pending_grace_ms).to eq(600_000)
      expect(config.trigger_dedupe_hours).to eq(168)
      expect(config.gateway?).to be(false)
      expect(config.queue_triggers?).to be(false)
    end

    it "reads process settings from the environment" do
      env = { "FLEET_SANDBOX_MODE" => "kubernetes", "FLEET_SANDBOX_ROOT" => "/var/fleet", "FLEET_SANDBOX_BIN" => "/x",
              "TEMPORAL_ADDRESS" => "t:7233", "TEMPORAL_NAMESPACE" => "prod", "VAULT_ADDR" => "http://v:8200",
              "VAULT_TOKEN" => "s.t", "APPA_RUNTIME_URL" => "http://127.0.0.1:18787",
              "FLEET_SANDBOX_ENV_PASSTHROUGH" => "LOKI_URL, GRAFANA_URL,", "KUBE_CONTEXT" => "kind",
              "KUBE_NAMESPACE" => "ns", "KUBECTL" => "/opt/kubectl", "FLEET_SANDBOX_READY_TIMEOUT" => "30",
              "FLEET_REAPER_GRACE_SECONDS" => "5", "FLEET_REAPER_PENDING_GRACE_MS" => "1500",
              "FLEET_TRIGGER_DEDUPE_HOURS" => "24",
              "DATABASE_URL" => "postgres://x",
              "FLEET_GATEWAY_URL" => "http://gw:8080", "FLEET_DATABASE_TRIGGER_SECRET" => "db-secret",
              "FLEET_APPA_AUTHORITY_SECRET" => "appa-secret" }
      config = described_class.from_env(env, values_path: "/nonexistent/values.yaml")
      expect(config.sandbox_mode).to eq("kubernetes")
      expect(config.sandbox_root).to eq("/var/fleet")
      expect(config.sandbox_bin).to eq("/x")
      expect(config.vault?).to be(true)
      expect(config.appa_runtime_url).to eq("http://127.0.0.1:18787")
      expect(config.appa_authority_secret).to eq("appa-secret")
      expect(config.appa_authority_url).to eq("http://gw:8080/appa/authority")
      expect(config.env_passthrough).to eq(%w[LOKI_URL GRAFANA_URL])
      expect(config.kube_context).to eq("kind")
      expect(config.kube_namespace).to eq("ns")
      expect(config.kubectl).to eq("/opt/kubectl")
      expect(config.ready_timeout_seconds).to eq(30)
      expect(config.reaper_grace_seconds).to eq(5)
      expect(config.reaper_pending_grace_ms).to eq(1500)
      expect(config.trigger_dedupe_hours).to eq(24)
      expect(config.database_url).to eq("postgres://x")
      expect([config.gateway?, config.gateway_url, config.database_trigger_secret])
        .to eq([true, "http://gw:8080", "db-secret"])
      expect(described_class.new(gateway_url: "http://gw:8080").gateway?).to be(false)
    end

    it "turns queue consumers on with the gateway URL and the queue source secret" do
      env = { "FLEET_GATEWAY_URL" => "http://gw:8080", "FLEET_QUEUE_TRIGGER_SECRET" => "q-secret",
              "FLEET_QUEUE_SYNC_SECONDS" => "2" }
      config = described_class.from_env(env, values_path: "/nonexistent/values.yaml")
      expect([config.queue_triggers?, config.queue_trigger_secret, config.gateway?, config.queue_sync_seconds])
        .to eq([true, "q-secret", false, 2])
      expect(described_class.new(queue_trigger_secret: "q").queue_triggers?).to be(false)
      expect(described_class.new.queue_sync_seconds).to eq(60)
    end

    it "takes the sandbox relay's forward target from FLEET_APPA_AUTHORITY_URL, else the gateway URL" do
      values = "/nonexistent/values.yaml"
      explicit = described_class.from_env({ "FLEET_APPA_AUTHORITY_URL" => "http://gw.svc/appa/authority",
                                            "FLEET_GATEWAY_URL" => "http://gw:8080/" }, values_path: values)
      expect(explicit.appa_authority_url).to eq("http://gw.svc/appa/authority")
      derived = described_class.from_env({ "FLEET_GATEWAY_URL" => "http://gw:8080/" }, values_path: values)
      expect(derived.appa_authority_url).to eq("http://gw:8080/appa/authority")
      expect(described_class.from_env({}, values_path: values).appa_authority_url).to be_nil
    end

    it "reads platform settings from the values file" do
      Dir.mktmpdir do |dir|
        path = File.join(dir, "values.yaml")
        File.write(path, <<~YAML)
          sandbox:
            runtimeClasses:
              strong:
                runtimeClassName: kata-fc
            scratch:
              medium: ""
            image: img:1
            appaRuntimeImage: appa:2
            serviceAccountPrefix: sbx-
            namespace: sandboxes
            platformEgress: ["temporal-frontend.temporal.svc:7233"]
          control:
            sandboxMode: kubernetes
            reaperGraceSeconds: 120
            reaperPendingGraceMs: 90000
        YAML
        config = described_class.from_env({}, values_path: path)
        expect(config.strong_runtime_class).to eq("kata-fc")
        expect(config.scratch_medium).to eq("")
        expect(config.sandbox_image).to eq("img:1")
        expect(config.appa_runtime_image).to eq("appa:2")
        expect(config.service_account_prefix).to eq("sbx-")
        expect(config.kube_namespace).to eq("sandboxes")
        expect(config.platform_egress).to eq(["temporal-frontend.temporal.svc:7233"])
        expect(config.sandbox_mode).to eq("kubernetes")
        expect(config.reaper_grace_seconds).to eq(120)
        expect(config.reaper_pending_grace_ms).to eq(90_000)
      end
    end

    it "treats an empty values file as no overrides and honours FLEET_PLATFORM_VALUES" do
      Dir.mktmpdir do |dir|
        path = File.join(dir, "values.yaml")
        File.write(path, "")
        config = described_class.from_env({ "FLEET_PLATFORM_VALUES" => path })
        expect(config.sandbox_image).to eq(described_class::DEFAULT_SANDBOX_IMAGE)
      end
    end

    it "reads the checked-in platform values by default" do
      config = described_class.from_env({})
      expect(config.scratch_medium).to eq("Memory")
      expect(config.service_account_prefix).to eq("fleet-run-")
      platform = YAML.safe_load_file(described_class::DEFAULT_VALUES_PATH).fetch("serviceAccounts")
      expect(platform["namespace"]).not_to eq(config.kube_namespace)
      expect(platform.keys).to contain_exactly("namespace", "brain", "control", "gateway")
    end

    it "refuses a sandbox namespace that is the platform's own, where IRSA roles live" do
      Dir.mktmpdir do |dir|
        path = File.join(dir, "values.yaml")
        File.write(path, "serviceAccounts:\n  namespace: fleet\nsandbox:\n  namespace: sandboxes\n")
        expect(described_class.from_env({}, values_path: path).kube_namespace).to eq("sandboxes")
        expect { described_class.from_env({ "KUBE_NAMESPACE" => "fleet" }, values_path: path) }
          .to raise_error(ArgumentError, /sandbox namespace "fleet" is the platform's own/)
      end
    end
  end
end
