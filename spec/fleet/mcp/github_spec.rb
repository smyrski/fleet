# typed: false
# frozen_string_literal: true

require "fleet"

RSpec.describe Fleet::MCP::Github do
  let(:app) { { "FLEET_GITHUB_APP_ID" => "42", "FLEET_GITHUB_APP_KEY" => "secret/fleet/github-app" } }

  it "mounts only with a GitHub App, against its API, with the output cap" do
    expect { described_class.from_env({}) }.to raise_error(ArgumentError, /no GitHub App is configured/)
    server = described_class.from_env(app.merge("FLEET_GITHUB_API_URL" => "https://ghe.example/api/v3",
                                                "FLEET_GITHUB_MAX_BYTES" => "1024"))
    expect(server.instance_variable_get(:@api)).to eq("https://ghe.example/api/v3")
    expect(server.instance_variable_get(:@max_bytes)).to eq(1024)
    expect(described_class.from_env(app).build.name).to eq("github")
  end
end
