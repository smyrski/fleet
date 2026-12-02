# typed: false
# frozen_string_literal: true

require "rails_helper"

RSpec.describe "POST /credentials/github", type: :request do
  let(:broker) { instance_double(Fleet::GithubApp::Broker) }
  let(:issued) do
    Fleet::GithubApp::Broker::Issued.new(token: "ghs_1", expires_at: "2026-11-08T13:00:00Z", ttl_seconds: 3600,
                                         host: "github.com")
  end

  before { Credentials::GithubController.broker = broker }

  after { Credentials::GithubController.broker = nil }

  define_method(:ask) do |body = { credential: "gh" }.to_json, token: "s.run"|
    post "/credentials/github", params: body,
                                headers: { "CONTENT_TYPE" => "application/json", "X-Vault-Token" => token }
  end

  define_method(:json) { response.parsed_body }

  it "returns the run's token for the named credential" do
    allow(broker).to receive(:issue).with(run_token: "s.run", credential: "gh").and_return(issued)
    ask
    expect(response).to have_http_status(:ok)
    expect(json).to eq("token" => "ghs_1", "expires_at" => "2026-11-08T13:00:00Z", "ttl_seconds" => 3600,
                       "host" => "github.com")
  end

  it "maps the broker's refusals to 401, 403 and 502, and a bad body to 400" do
    allow(broker).to receive(:issue).and_raise(Fleet::GithubApp::Broker::Unauthenticated, "no run token")
    ask(token: "")
    expect(response).to have_http_status(:unauthorized)
    expect(json).to eq("error" => "unauthorized")
    allow(broker).to receive(:issue).and_raise(Fleet::GithubApp::Broker::Denied, "run run_1 is not open")
    ask
    expect([response.status, json]).to eq([403, { "error" => "run run_1 is not open" }])
    allow(broker).to receive(:issue).and_raise(Fleet::GithubApp::Api::Error, "GitHub POST x failed with HTTP 500")
    ask
    expect(response).to have_http_status(:bad_gateway)
    allow(broker).to receive(:issue).and_raise(Fleet::GithubApp::Broker::Error, "no GitHub App private key")
    ask
    expect(response).to have_http_status(:bad_gateway)
    ask({ credential: 1 }.to_json)
    expect([response.status, json]).to eq([400, { "error" => "credential must be a string" }])
  end

  it "answers 503 when no app is configured" do
    Credentials::GithubController.broker = nil
    allow(Fleet::GithubApp).to receive(:broker).and_return(nil)
    ask
    expect(response).to have_http_status(:service_unavailable)
  end
end
