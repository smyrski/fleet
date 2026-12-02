# typed: false
# frozen_string_literal: true

require "tmpdir"
require "fleet/controller"

RSpec.describe Fleet::Controller::AppaCli do
  let(:dir) { Dir.mktmpdir("appa-cli") }
  let(:config) { File.join(dir, "appa.toml") }
  let(:stub) { ENV.fetch("FLEET_APPA_BIN") }

  before do
    File.write(config, <<~TOML)
      [policy]
      version = 2

      [externals.authority.fleet-approval]
      url = "https://gateway.example/appa/authority"
      token_env = "APPA_FLEET_AUTHORITY_TOKEN"
      timeout_ms = 1000
      max_body_bytes = 65536
    TOML
    FileUtils.mkdir_p(File.join(dir, "policy"))
    File.write(File.join(dir, "policy", "basic.appa"), "appa/do_something {\n}\nexpect allow\n")
  end

  after { FileUtils.rm_rf(dir) }

  it "gives each APPA_* token variable the config names a placeholder, unless the caller set it" do
    cli = described_class.new(binary: stub)
    expect(cli.token_placeholders(config)).to eq("APPA_FLEET_AUTHORITY_TOKEN" => "fleet-validate-offline")
    set = described_class.new(binary: stub, env: { "APPA_FLEET_AUTHORITY_TOKEN" => "real" })
    expect(set.token_placeholders(config)).to eq({})
    expect(cli.token_placeholders(File.join(dir, "missing.toml"))).to eq({})
  end

  it "lets describe and replay load a config whose authority token is not set in the environment" do
    cli = described_class.new(binary: stub)
    expect(cli.describe(config).ok).to be(true)
    expect(cli.replay(config, File.join(dir, "policy")).ok).to be(true)
  end

  it "uses a stub that refuses such a config without the token, like the real CLI" do
    output, status = Open3.capture2e({ "APPA_FLEET_AUTHORITY_TOKEN" => nil }, stub, "describe", "--config", config,
                                     "--check")
    expect(status.exitstatus).to eq(1)
    expect(output).to include("APPA_FLEET_AUTHORITY_TOKEN, which is not set")
    _, replay = Open3.capture2e({ "APPA_FLEET_AUTHORITY_TOKEN" => nil }, stub, "replay", "--config", config, dir)
    expect(replay.exitstatus).to eq(2)
  end
end
