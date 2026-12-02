# typed: false
# frozen_string_literal: true

require "fleet/dev"

RSpec.describe Fleet::Dev::Config do
  define_method(:config) { |env = {}| described_class.from_env(env, root: "/repo") }

  it "defaults every value so a bare environment works" do
    cfg = config("FLEET_DEV_PROJECT" => "  ", "FLEET_DEV_LLM" => "")
    expect([cfg.project, cfg.llm, cfg.vault, cfg.appa, cfg.source_db]).to eq(["fleet-dev", "fake", false, false, false])
    expect(cfg.ports).to eq(described_class::PORTS.transform_values(&:last))
    expect(cfg.fake_llm?).to be(true)
  end

  it "reads the project, the LLM mode, the ports and the flags from FLEET_DEV_* variables" do
    cfg = config("FLEET_DEV_PROJECT" => "my_proj-2", "FLEET_DEV_LLM" => " REAL ", "FLEET_DEV_RAILS_PORT" => " 4000 ",
                 "FLEET_DEV_VAULT" => "Yes", "FLEET_DEV_APPA" => "on", "FLEET_DEV_SOURCE_DB" => "1")
    expect([cfg.project, cfg.llm, cfg.fake_llm?]).to eq(["my_proj-2", "real", false])
    expect(cfg.ports.fetch("rails")).to eq(4000)
    expect([cfg.vault, cfg.appa, cfg.source_db]).to eq([true, true, true])
    expect(config("FLEET_DEV_VAULT" => "nope").vault).to be(false)
  end

  it "rejects a project name compose would not accept" do
    expect { config("FLEET_DEV_PROJECT" => "Bad Name") }
      .to raise_error(Fleet::Dev::Error, /FLEET_DEV_PROJECT "Bad Name" must be lowercase/)
  end

  it "rejects an LLM mode other than fake or real" do
    expect { config("FLEET_DEV_LLM" => "mock") }
      .to raise_error(Fleet::Dev::Error, 'FLEET_DEV_LLM must be fake or real, not "mock"')
  end

  it "rejects a port that is not a number in range" do
    %w[abc 0 65536 12x].each do |raw|
      expect { config("FLEET_DEV_POSTGRES_PORT" => raw) }
        .to raise_error(Fleet::Dev::Error,
                        "FLEET_DEV_POSTGRES_PORT must be a port number (1-65535), not #{raw.inspect}")
    end
    expect(config("FLEET_DEV_POSTGRES_PORT" => "65535").ports.fetch("postgres")).to eq(65_535)
  end

  it "starts only the fake LLM profile by default, and every profile and service when all are on" do
    expect(config.profiles).to eq(["fake-llm"])
    expect(config.services).to eq(%w[postgres temporal sqs fake-llm])
    all = config("FLEET_DEV_VAULT" => "1", "FLEET_DEV_APPA" => "1", "FLEET_DEV_SOURCE_DB" => "1")
    expect(all.profiles).to eq(%w[fake-llm source-db vault appa])
    expect(all.services).to eq(described_class::SERVICES.keys)
    real = config("FLEET_DEV_LLM" => "real")
    expect(real.profiles).to eq([])
    expect(real.services).to eq(%w[postgres temporal sqs])
  end

  it "lists the host ports up needs, with the relay's under OpenAPPA" do
    expect(config.host_ports.keys).to eq(%w[rails postgres temporal temporal_ui sqs fake_llm])
    expect(config.host_ports(["sqs"])).to eq("rails" => 53_000, "sqs" => 59_324)
    appa = config("FLEET_DEV_APPA" => "1")
    expect(appa.host_ports(["appa-loopback"])).to eq("rails" => 53_000, "appa_relay" => 58_788)
    expect(appa.host_ports.keys).to include("appa", "appa_relay")
    expect(config.port_variable("vault")).to eq("FLEET_DEV_VAULT_PORT")
  end

  it "derives paths and URLs from the root, the project and the ports" do
    cfg = config
    work = "/repo/tmp/dev/fleet-dev"
    expect([cfg.work_dir, cfg.log_dir, cfg.secrets_path, cfg.bundle_root, cfg.sandbox_root, cfg.agents_dir])
      .to eq([work, "#{work}/logs", "#{work}/secrets.json", "#{work}/bundles", "#{work}/sandboxes", "#{work}/agents"])
    expect([cfg.model_config_path, cfg.appa_policy_path, cfg.compose_file])
      .to eq(["#{work}/model_config.yaml", "#{work}/appa/appa.toml", "/repo/compose.dev.yaml"])
    expect(cfg.database_url).to eq("postgres://fleet:fleet@127.0.0.1:55432/fleet_dev")
    expect(cfg.source_database_url).to eq("postgres://source:source@127.0.0.1:55433/source")
    expect([cfg.temporal_address, cfg.gateway_url]).to eq(["127.0.0.1:57233", "http://127.0.0.1:53000"])
    expect(cfg.queue_url).to eq("http://127.0.0.1:59324/000000000000/fleet-dev-hello")
  end

  it "hands compose every port, the project and, under OpenAPPA, the policy path" do
    env = config.compose_env
    expect(env).to include("FLEET_DEV_PROJECT" => "fleet-dev", "FLEET_DEV_RAILS_PORT" => "53000")
    expect(env.keys).not_to include("FLEET_DEV_APPA_CONFIG")
    expect(config("FLEET_DEV_APPA" => "1").compose_env["FLEET_DEV_APPA_CONFIG"])
      .to eq("/repo/tmp/dev/fleet-dev/appa/appa.toml")
  end
end
