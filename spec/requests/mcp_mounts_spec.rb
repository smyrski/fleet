# typed: false
# frozen_string_literal: true

require "rails_helper"
require "support/factories"

RSpec.describe "MCP mounts", type: :request do
  let(:store) { Fleet::Registry::ActiveRecordStore.new }
  let(:plan) do
    Factories.run_plan(mcp_servers: [Fleet::Contracts::McpServerSpec.new(name: "loki", transport: "streamable",
                                                                         service: true)])
  end
  let(:bearer) do
    token, digest = Fleet::Registry::MountTokens.mint
    store.mount_tokens.issue(Fleet::Registry::MountTokenRecord.new(digest: digest, run_id: "run_1", plan: plan,
                                                                   created_at: "2026-11-13T00:00:00Z"))
    token
  end
  let(:tools_list) { { jsonrpc: "2.0", id: 1, method: "tools/list", params: {} }.to_json }
  let(:headers) { { "CONTENT_TYPE" => "application/json", "ACCEPT" => "application/json, text/event-stream" } }

  before do
    Fleet::MCP::Mounts.env = { "LOKI_URL" => "http://loki.test" }
    Fleet::MCP::Mounts.store = store
    store.create_run(Factories.run_record(run_id: "run_1", status: "running"))
    Rails.application.reload_routes!
  end

  after do
    Fleet::MCP::Mounts.env = nil
    Fleet::MCP::Mounts.store = nil
    Rails.application.reload_routes!
  end

  it "serves the Loki tool service at /mcp/loki to a live run's mount bearer only" do
    post "/mcp/loki", params: tools_list, headers: headers
    expect(response).to have_http_status(:unauthorized)
    post "/mcp/loki", params: tools_list, headers: headers.merge("AUTHORIZATION" => "Bearer #{bearer}")
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("result",
                                    "tools").pluck("name")).to contain_exactly("query", "label_values", "labels",
                                                                               "series")
    get "/mcp/loki/health"
    expect(response).to have_http_status(:ok)
  end

  it "keeps only the bearer's digest, with the plan, and refuses the bearer once the run's are revoked" do
    token = bearer
    row = Registry::MountToken.find_by(run_id: "run_1")
    expect(row.digest).to eq(Fleet::Registry::MountTokens.digest(token))
    expect(Registry::MountToken.where("digest = ? OR plan LIKE ?", token, "%#{token}%")).to be_empty
    expect(store.mount_tokens.resolve(token).plan.mcp_servers.map(&:name)).to eq(["loki"])
    store.mount_tokens.issue(Fleet::Registry::MountTokenRecord.new(digest: row.digest, run_id: "run_1", plan: plan,
                                                                   created_at: "2026-11-13T09:00:00Z"))
    expect(Registry::MountToken.count).to eq(1) # issuing is idempotent on the digest
    expect(store.mount_tokens.revoke_run("run_1", now: "2026-11-13T01:00:00Z")).to eq(1)
    expect(store.mount_tokens.resolve(token)).to be_nil
    post "/mcp/loki", params: tools_list, headers: headers.merge("AUTHORIZATION" => "Bearer #{token}")
    expect(response).to have_http_status(:unauthorized)
  end

  it "does not mount servers that are not configured" do
    post "/mcp/notion", params: tools_list, headers: headers
    expect(response).to have_http_status(:not_found)
  end
end
