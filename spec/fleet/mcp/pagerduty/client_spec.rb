# typed: false
# frozen_string_literal: true

require "fleet"

RSpec.describe Fleet::MCP::Pagerduty::Client do
  let(:client) { described_class.new(token: "pd-secret", api: "https://pd.test/", from: "bot@acme.example") }
  let(:json) { { "Content-Type" => "application/json" } }

  it "reads with the token and the v2 Accept header, and no From" do
    stub = stub_request(:get, "https://pd.test/incidents?service_ids%5B%5D=PF9KMXH&limit=5")
           .with(headers: { "Authorization" => "Token token=pd-secret",
                            "Accept" => "application/vnd.pagerduty+json;version=2" })
           .to_return(status: 200, body: { incidents: [] }.to_json, headers: json)
    expect(client.get("/incidents", [["service_ids[]", "PF9KMXH"], %w[limit 5]])).to eq("incidents" => [])
    expect(stub).to have_been_requested
    expect(a_request(:get, /pd.test/).with { |r| r.headers.key?("From") }).not_to have_been_made
    stub_request(:get, "https://pd.test/abilities").to_return(status: 200, body: "")
    expect(client.get("/abilities")).to eq({})
  end

  it "writes JSON with the From email" do
    body = { "incident" => { "type" => "incident_reference", "status" => "acknowledged" } }
    put = stub_request(:put, "https://pd.test/incidents/Q1")
          .with(body: body.to_json, headers: { "From" => "bot@acme.example", "Content-Type" => "application/json",
                                               "Authorization" => "Token token=pd-secret" })
          .to_return(status: 200, body: { incident: { id: "Q1" } }.to_json)
    post = stub_request(:post, "https://pd.test/incidents/Q1/notes")
           .with(headers: { "From" => "bot@acme.example" }).to_return(status: 201, body: { note: {} }.to_json)
    expect(client.put("/incidents/Q1", body)).to eq("incident" => { "id" => "Q1" })
    expect(client.post("/incidents/Q1/notes", { "note" => {} })).to eq("note" => {})
    expect([put, post]).to all(have_been_requested)
  end

  it "refuses a write without a From email before sending it" do
    reader = described_class.new(token: "t")
    expect { reader.post("/incidents", {}) }.to raise_error(described_class::Error, /need a From email/)
    expect(reader.inspect).to eq("#<Fleet::MCP::Pagerduty::Client api=https://api.pagerduty.com [REDACTED]>")
  end

  it "names PagerDuty's error, its status and the path, never the token" do
    error = { error: { message: "Invalid Input Provided", code: 2001,
                       errors: ["Open incident with matching dedup key"] } }
    stub_request(:post, "https://pd.test/incidents").to_return(status: 400, body: error.to_json)
    expect { client.post("/incidents", {}) }.to raise_error(described_class::Error) { |e|
      expect(e.message).to eq("pagerduty /incidents returned HTTP 400: Invalid Input Provided: Open incident with " \
                              "matching dedup key")
      expect(e.status).to eq(400)
    }
    { "<html>busy</html>" => "<html>busy</html>", "[1]" => "[1]", '{"error":"nope"}' => '{"error":"nope"}' }
      .each do |answer, reason|
        stub_request(:get, "https://pd.test/x").to_return(status: 503, body: answer)
        expect { client.get("/x") }.to raise_error(described_class::Error, "pagerduty /x returned HTTP 503: #{reason}")
      end
  end

  it "wraps bodies that are not objects, invalid JSON and connection failures" do
    stub_request(:get, "https://pd.test/a").to_return(status: 200, body: "[]")
    expect { client.get("/a") }.to raise_error(described_class::Error, /non-object body/)
    stub_request(:get, "https://pd.test/b").to_return(status: 200, body: "{")
    expect { client.get("/b") }.to raise_error(described_class::Error, /invalid JSON/)
    stub_request(:get, "https://pd.test/c").to_raise(Errno::ECONNREFUSED)
    expect { client.get("/c") }.to raise_error(described_class::Error, /request failed: Errno::ECONNREFUSED/)
    expect(client.to_s).not_to include("pd-secret")
  end
end
