# typed: false
# frozen_string_literal: true

require "tmpdir"
require "yaml"
require "fleet/dev/environment"

RSpec.describe Fleet::Dev::Environment do
  let(:root) { Dir.mktmpdir("dev-env") }
  let(:secrets) do
    Fleet::Dev::Secrets.new(secret_key_base: "skb", ui_password: "pw",
                            webhooks: Fleet::Dev::Secrets::SOURCES.to_h { |s| [s, "hook-#{s}"] })
  end
  let(:providers) { { "ANTHROPIC_API_KEY" => "sk-real" } }

  define_method(:config) { |env = {}| Fleet::Dev::Config.from_env(env, root: root) }
  define_method(:environment) do |env = {}, platform = "arm64-darwin24"|
    described_class.new(config(env), secrets, providers: providers, platform: platform)
  end

  after { FileUtils.rm_rf(root) }

  it "points every process at the dev project, without Vault by default" do
    common = environment.for("rails")
    expect(common).to include(
      "RAILS_ENV" => "development", "DATABASE_URL" => "postgres://fleet:fleet@127.0.0.1:55432/fleet_dev",
      "SECRET_KEY_BASE" => "skb", "FLEET_UI_PASSWORD" => "pw", "FLEET_DATABASE_TRIGGER_SECRET" => "hook-database",
      "FLEET_QUEUE_TRIGGER_SECRET" => "hook-queue", "FLEET_APPA_AUTHORITY_SECRET" => "hook-appa",
      "VAULT_ADDR" => nil, "VAULT_TOKEN" => nil, "FLEET_DEV_LLM" => "fake", "FLEET_DEV_VAULT" => "0",
      "FLEET_DEV_APPA" => "0", "FLEET_DEV_SOURCE_DB" => "0", "FLEET_DEV_PROJECT" => "fleet-dev",
      "FLEET_MODEL_CONFIG" => File.join(root, "tmp/dev/fleet-dev/model_config.yaml"),
      "BUNDLE_GEMFILE" => File.join(root, "Gemfile")
    )
    expect(JSON.parse(common.fetch("FLEET_WEBHOOK_SECRETS"))).to eq(secrets.webhooks)
    expect(common.fetch("RUBYOPT")).to end_with(File.join(root, "lib/fleet/dev/sync_output.rb"))
    expect(common).to eq(environment.common)
  end

  it "sets Vault and the flags when they are on" do
    env = environment("FLEET_DEV_VAULT" => "1", "FLEET_DEV_APPA" => "1", "FLEET_DEV_SOURCE_DB" => "1").for("rails")
    expect(env).to include("VAULT_ADDR" => "http://127.0.0.1:58200", "VAULT_TOKEN" => "root",
                           "FLEET_DEV_VAULT" => "1", "FLEET_DEV_APPA" => "1", "FLEET_DEV_SOURCE_DB" => "1")
  end

  it "points the brain at the fake LLM in fake mode and at the provider keys in real mode" do
    fake = environment.for("brain")
    expect(fake).to include("FLEET_EAGER_LOAD" => "1", "ANTHROPIC_API_KEY" => "fake-dev-key",
                            "ANTHROPIC_API_BASE" => "http://127.0.0.1:58080",
                            "OPENAI_API_BASE" => "http://127.0.0.1:58080/v1",
                            "FLEET_TRITON_BASE_URL" => "http://127.0.0.1:58080/v1")
    real = environment("FLEET_DEV_LLM" => "real").for("brain")
    expect(real).to include("ANTHROPIC_API_KEY" => "sk-real", "FLEET_EAGER_LOAD" => "1")
    expect(real).not_to include("ANTHROPIC_API_BASE")
    expect(real.fetch("FLEET_MODEL_CONFIG")).to eq(File.join(root, "lib", "fleet", "model_config.yaml"))
  end

  it "gives control ElasticMQ credentials and, without OpenAPPA, no relay" do
    env = environment.for("control")
    expect(env).to include("FLEET_EAGER_LOAD" => "1", "AWS_ACCESS_KEY_ID" => "fleet-dev", "AWS_PROFILE" => nil)
    expect(env).not_to include("APPA_RUNTIME_URL")
  end

  it "binds the OpenAPPA relay on every interface on Linux and on loopback elsewhere" do
    linux = environment({ "FLEET_DEV_APPA" => "1" }, "x86_64-linux").for("control")
    expect(linux).to include("APPA_RUNTIME_URL" => "http://127.0.0.1:58787", "FLEET_APPA_RELAY_PORT" => "58788",
                             "FLEET_APPA_RELAY_HOST" => "0.0.0.0")
    darwin = environment({ "FLEET_DEV_APPA" => "1" }, "arm64-darwin24").for("control")
    expect(darwin.fetch("FLEET_APPA_RELAY_HOST")).to eq("127.0.0.1")
    expect(described_class.new(config, secrets).for("control")).not_to include("FLEET_APPA_RELAY_HOST")
  end

  it "writes the platform model config with the fake aliases, only in fake mode" do
    FileUtils.mkdir_p(File.join(root, "lib", "fleet"))
    FileUtils.cp(File.expand_path("../../../lib/fleet/model_config.yaml", __dir__), File.join(root, "lib", "fleet"))
    environment("FLEET_DEV_LLM" => "real").write_model_config
    expect(File.exist?(config.model_config_path)).to be(false)
    environment.write_model_config
    written = YAML.safe_load_file(config.model_config_path)
    expect(written.fetch("aliases")).to eq(described_class::FAKE_ALIASES)
    expect(written.fetch("providers")).to eq(YAML.safe_load_file(File.join(root, "lib/fleet/model_config.yaml"))
                                               .fetch("providers"))
  end

  it "takes provider variables from the shell before .env and needs a credential" do
    found = described_class.providers(
      dotenv: { "ANTHROPIC_API_KEY" => "from-dotenv", "OPENAI_API_KEY" => "dotenv-openai", "UNRELATED" => "x" },
      shell: { "ANTHROPIC_API_KEY" => "from-shell", "OPENAI_API_KEY" => "", "AWS_REGION" => nil }
    )
    expect(found).to eq("ANTHROPIC_API_KEY" => "from-shell", "OPENAI_API_KEY" => "dotenv-openai")
    expect(described_class.providers(dotenv: {}, shell: { "AWS_PROFILE" => "dev" })).to eq("AWS_PROFILE" => "dev")
    expect { described_class.providers(dotenv: { "AWS_REGION" => "us-east-1" }, shell: {}) }
      .to raise_error(Fleet::Dev::Error, /FLEET_DEV_LLM=real needs a provider key: set one of ANTHROPIC_API_KEY/)
  end
end
