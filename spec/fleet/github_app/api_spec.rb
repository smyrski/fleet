# typed: false
# frozen_string_literal: true

require "rack"
require "fleet/github_app/api"
require "fleet/testing/fake_github"

RSpec.describe Fleet::GithubApp::Api do
  subject(:api) { described_class.new(url: "https://api.github.test/") }

  let(:key) { OpenSSL::PKey::RSA.new(2048) }
  let(:fake) { Fleet::Testing::FakeGithub::App.new(public_key: key.public_key, app_id: "42", installations: { "org" => 7 }) }
  let(:jwt) { Fleet::GithubApp::Jwt.encode(app_id: "42", key: key, now_ms: Integer(Time.now.to_f * 1000)) }
  let(:error) { described_class::Error }

  before { stub_request(:any, /api\.github\.test/).to_rack(fake) }

  it "finds the installation, mints a scoped token and revokes it" do
    expect(api.installation_id(jwt, "org", "api")).to eq(7)
    token = api.create_token(jwt, 7, repositories: %w[api web], permissions: { "contents" => "read" })
    expect(token.repositories).to eq(%w[api web])
    expect(token.permissions).to eq("contents" => "read")
    expect(token.expires_at).to match(/\A\d{4}-\d\d-\d\dT/)
    expect(token.inspect).not_to include(token.token)
    expect(token.to_s).to include("[REDACTED]")
    expect(api.revoke(token.token)).to be(true)
    expect(api.revoke(token.token)).to be(true) # 401: already revoked
    expect(fake.tokens.first["revoked"]).to be(true)
  end

  it "sends GitHub's media type, API version and the app JWT" do
    api.installation_id(jwt, "org", "api")
    expect(a_request(:get, "https://api.github.test/repos/org/api/installation")
      .with(headers: { "Authorization" => "Bearer #{jwt}", "Accept" => "application/vnd.github+json",
                       "X-GitHub-Api-Version" => "2022-11-28" })).to have_been_made
  end

  it "reports failures by status only" do
    expect { api.installation_id(jwt, "other", "api") }
      .to raise_error(error, "GitHub GET /repos/other/api/installation failed with HTTP 404")
    expect { api.create_token("bad", 7, repositories: ["api"], permissions: { "contents" => "read" }) }
      .to raise_error(error, /POST .* HTTP 401/)
  end

  it "rejects answers without an id, a token or JSON, and network failures" do
    stub_request(:get, %r{/installation\z}).to_return(status: 200, body: "{}")
    expect { api.installation_id(jwt, "org", "api") }.to raise_error(error, /no installation id/)
    stub_request(:post, %r{/access_tokens\z}).to_return(status: 201, body: "[]")
    expect { api.create_token(jwt, 7, repositories: [], permissions: {}) }.to raise_error(error, /no token/)
    stub_request(:post, %r{/access_tokens\z}).to_return(status: 201, body: "<html>")
    expect { api.create_token(jwt, 7, repositories: [], permissions: {}) }.to raise_error(error, /not JSON/)
    stub_request(:delete, %r{/installation/token\z}).to_return(status: 500, body: "")
    expect { api.revoke("t") }.to raise_error(error, /HTTP 500/)
    stub_request(:delete, %r{/installation/token\z}).to_raise(Errno::ECONNREFUSED)
    expect { api.revoke("t") }.to raise_error(error, "GitHub request to /installation/token failed: Errno::ECONNREFUSED")
  end

  it "reads a minted token without permissions or repositories as empty" do
    stub_request(:post, %r{/access_tokens\z}).to_return(status: 201, body: { token: "t" }.to_json)
    token = api.create_token(jwt, 7, repositories: [], permissions: {})
    expect([token.permissions, token.repositories, token.expires_at]).to eq([{}, [], ""])
  end
end
