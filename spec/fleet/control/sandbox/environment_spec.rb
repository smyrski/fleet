# typed: false
# frozen_string_literal: true

require "fleet/control/sandbox/environment"
require "support/factories"

RSpec.describe Fleet::Control::Sandbox::Environment do
  let(:input) do
    Fleet::Contracts::SandboxStartInput.new(run_id: "run_1", plan: Factories.run_plan, bundle_uri: "file:///b",
                                            task_queue: "sandbox-run_1", wallclock_seconds: 900)
  end

  it "builds the full environment when Vault and the APPA runtime are configured" do
    config = Fleet::Control::Config.new(vault_address: "http://v:8200", vault_token: "s.t",
                                        appa_runtime_url: "http://127.0.0.1:18787", env_passthrough: %w[LOKI_URL X])
    env = described_class.build(config: config, input: input, bundle_dir: "/bundle",
                                process_env: { "LOKI_URL" => "http://loki", "SECRET" => "no" })
    expect(env).to eq(
      "FLEET_RUN_ID" => "run_1", "FLEET_TASK_QUEUE" => "sandbox-run_1", "FLEET_BUNDLE_DIR" => "/bundle",
      "FLEET_AGENT" => "payments/k8s-alert-triage", "FLEET_WALLCLOCK_SECONDS" => "900",
      "FLEET_FLOW_ENFORCEMENT" => "observe", "TEMPORAL_ADDRESS" => "localhost:7233", "TEMPORAL_NAMESPACE" => "default",
      "VAULT_ADDR" => "http://v:8200", "APPA_RUNTIME_URL" => "http://127.0.0.1:18787", "LOKI_URL" => "http://loki",
      "FLEET_SHELL_NETWORK" => "host"
    )
    expect(env).not_to have_key("VAULT_TOKEN")
    pod = described_class.build(config: Fleet::Control::Config.new(sandbox_mode: "kubernetes"), input: input,
                                bundle_dir: "/bundle")
    expect(pod["FLEET_SHELL_NETWORK"]).to eq("isolated") # every pod's shell gets its own network namespace
    with_port = described_class.build(config: config, input: input, bundle_dir: "/bundle", scripts_port: 0)
    expect(with_port["FLEET_SCRIPTS_PORT"]).to eq("0")
  end

  it "never passes the platform's own AWS identity to a sandbox, even when the passthrough list names it" do
    identity = Fleet::AwsCredentials::IDENTITY_ENV.to_h { |name| [name, "platform"] }
    config = Fleet::Control::Config.new(env_passthrough: ["LOKI_URL", "AWS_REGION", *identity.keys])
    env = described_class.build(config: config, input: input, bundle_dir: "/bundle",
                                process_env: identity.merge("LOKI_URL" => "http://loki", "AWS_REGION" => "eu-west-1"))
    expect(env.keys & identity.keys).to eq([])
    expect(env).to include("LOKI_URL" => "http://loki", "AWS_REGION" => "eu-west-1")
  end

  it "passes on control's tracing settings but never the exporter's headers or certificates" do
    tracing = { "OTEL_EXPORTER_OTLP_ENDPOINT" => "http://collector:4318", "OTEL_BSP_SCHEDULE_DELAY" => "500",
                "FLEET_OTEL" => "1", "OTEL_TRACES_SAMPLER" => "parentbased_always_on" }
    withheld = { "OTEL_EXPORTER_OTLP_HEADERS" => "authorization=Bearer x", "OTEL_EXPORTER_OTLP_CERTIFICATE" => "/c.pem",
                 "OTEL_EXPORTER_OTLP_TIMEOUT" => nil }
    env = described_class.build(config: Fleet::Control::Config.new, input: input, bundle_dir: "/bundle",
                                process_env: tracing.merge(withheld))
    expect(env).to include(tracing)
    expect(env.keys & withheld.keys).to eq([])
  end

  it "omits optional names when they are not configured" do
    env = described_class.build(config: Fleet::Control::Config.new, input: input, bundle_dir: "/bundle")
    expect(env.keys).not_to include("VAULT_ADDR", "APPA_RUNTIME_URL", "LOKI_URL")
  end

  it "wraps the Vault and OpenAPPA authority tokens as the secrets" do
    expect(described_class.secrets("s.x")).to eq("VAULT_TOKEN" => "s.x")
    expect(described_class.secrets(nil)).to eq({})
    expect(described_class.secrets(nil, appa_token: "r.sig")).to eq("FLEET_APPA_AUTHORITY_TOKEN" => "r.sig")
  end

  it "mints the run's authority token in both modes when the appa secret is configured" do
    pods = Fleet::Control::Config.new(sandbox_mode: "kubernetes", appa_authority_secret: "k")
    expect(described_class.appa_token(pods, "run_1")).to eq(Fleet::AppaIdentity.run_token("k", "run_1"))
    local = Fleet::Control::Config.new(appa_authority_secret: "k")
    expect(described_class.appa_token(local, "run_1")).to eq(Fleet::AppaIdentity.run_token("k", "run_1"))
    expect(described_class.appa_token(Fleet::Control::Config.new(sandbox_mode: "kubernetes"), "run_1")).to be_nil
  end

  it "tells the sandbox where its authority relay forwards consults" do
    config = Fleet::Control::Config.new(appa_authority_url: "http://gw.fleet.svc/appa/authority")
    env = described_class.build(config: config, input: input, bundle_dir: "/bundle")
    expect(env["FLEET_APPA_AUTHORITY_URL"]).to eq("http://gw.fleet.svc/appa/authority")
  end
end
