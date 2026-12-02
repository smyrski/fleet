# typed: false
# frozen_string_literal: true

require "fleet/github_app"

RSpec.describe Fleet::GithubApp do
  let(:store) { Fleet::Registry::MemoryStore.new }
  let(:app_env) do
    { "FLEET_GITHUB_APP_ID" => "42", "FLEET_GITHUB_APP_KEY" => "secret/fleet/github-app",
      "VAULT_ADDR" => "http://vault.test:8200", "VAULT_TOKEN" => "s.control" }
  end

  it "reads the app from the environment, with GitHub.com defaults" do
    config = Fleet::GithubApp::Config.from_env({})
    expect([config.app?, config.api_url, config.host, config.records_path])
      .to eq([false, "https://api.github.com", "github.com", "secret/fleet/github-tokens"])
    config = Fleet::GithubApp::Config.from_env(app_env.merge("FLEET_GITHUB_API_URL" => "https://ghe/api/v3",
                                                             "FLEET_GITHUB_HOST" => "ghe",
                                                             "FLEET_GITHUB_TOKEN_RECORDS" => "kv/gh"))
    expect([config.app?, config.app_id, config.key_path, config.api_url, config.host, config.records_path])
      .to eq([true, "42", "secret/fleet/github-app", "https://ghe/api/v3", "ghe", "kv/gh"])
  end

  it "builds the broker only with an app and Vault" do
    expect(described_class.broker(env: app_env, store: store)).to be_a(Fleet::GithubApp::Broker)
    expect(described_class.broker(env: app_env.except("VAULT_TOKEN"), store: store)).to be_nil
    expect(described_class.broker(env: app_env.except("VAULT_ADDR"), store: store)).to be_nil
    expect(described_class.broker(env: app_env.except("FLEET_GITHUB_APP_ID"), store: store)).to be_nil
  end

  it "builds the records control revokes only with an app" do
    expect(described_class.records(env: app_env, address: "http://v", token: "t"))
      .to be_a(Fleet::GithubApp::TokenRecords)
    expect(described_class.records(env: {}, address: "http://v", token: "t")).to be_nil
  end
end
