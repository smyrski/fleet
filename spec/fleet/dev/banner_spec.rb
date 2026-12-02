# typed: false
# frozen_string_literal: true

require "fleet/dev/banner"

RSpec.describe Fleet::Dev::Banner do
  let(:secrets) { Fleet::Dev::Secrets.new(secret_key_base: "skb", ui_password: "pw-123", webhooks: {}) }

  define_method(:banner) do |env|
    described_class.new(Fleet::Dev::Config.from_env(env, root: "/repo"), secrets).to_s
  end

  it "lists every optional service that is on, with the fake LLM" do
    text = banner("FLEET_DEV_VAULT" => "1", "FLEET_DEV_APPA" => "1", "FLEET_DEV_SOURCE_DB" => "1")
    expect(text).to include("fleet is up (project fleet-dev, LLM: fake (deploy/dev/fake_llm.yaml))")
    expect(text).to include("Fleet UI      http://127.0.0.1:53000/ui           user: anything, password: pw-123")
    expect(text).to include(
      "  Postgres      postgres://fleet:fleet@127.0.0.1:55432/fleet_dev\n  " \
      "Fake LLM      http://127.0.0.1:58080/_fake/requests\n  " \
      "Source DB     postgres://source:source@127.0.0.1:55433/source\n  " \
      "Vault         http://127.0.0.1:58200   token: root\n  " \
      "OpenAPPA      http://127.0.0.1:58787\n\nStart a run"
    )
    expect(text).to include("SQS message on fleet-dev-hello", "aws --endpoint-url http://127.0.0.1:59324")
  end

  it "lists no optional service with a real LLM and nothing else on" do
    text = banner("FLEET_DEV_LLM" => "real")
    expect(text).to include("LLM: real (provider keys from .env)")
    expect(text).to include("  Postgres      postgres://fleet:fleet@127.0.0.1:55432/fleet_dev\n\nStart a run")
    expect(text).not_to include("Fake LLM", "Source DB", "Vault ", "OpenAPPA")
  end
end
