# typed: false
# frozen_string_literal: true

require "fleet"

RSpec.describe Fleet::MCP::Github::Client do
  subject(:client) { described_class.new(token: "ghs_secret", api: "https://api.github.test/") }

  it "sends the token, the API version and JSON, and never prints the token" do
    stub = stub_request(:post, "https://api.github.test/repos/a/b/issues")
           .with(headers: { "Authorization" => "Bearer ghs_secret", "X-GitHub-Api-Version" => "2022-11-28",
                            "Accept" => "application/vnd.github+json", "Content-Type" => "application/json" },
                 body: { title: "t" }.to_json)
           .to_return(status: 201, body: { number: 1 }.to_json)
    expect(client.post("/repos/a/b/issues", { title: "t" })).to eq("number" => 1)
    expect(stub).to have_been_requested
    expect(client.inspect).to eq("#<Fleet::MCP::Github::Client api=https://api.github.test [REDACTED]>")
    expect(client.to_s).not_to include("ghs_secret")
  end

  it "drops nil query parameters and passes a custom Accept" do
    stub_request(:get, "https://api.github.test/search/code?q=x")
      .with(headers: { "Accept" => "application/vnd.github.text-match+json" }).to_return(status: 200, body: "[]")
    expect(client.get("/search/code", { "q" => "x", "page" => nil }, accept: "application/vnd.github.text-match+json"))
      .to eq([])
  end

  it "answers 204 with an empty object" do
    stub_request(:delete, "https://api.github.test/x").to_return(status: 204, body: "")
    expect(client.request("DELETE", "/x")).to eq({})
  end

  it "names the status and GitHub's message on failure" do
    stub_request(:put, "https://api.github.test/m").to_return(
      status: 422, body: { message: "Validation Failed",
                           errors: [{ message: "bad" }, { code: "missing" }, "plain"] }.to_json
    )
    expect { client.put("/m", {}) }.to raise_error(described_class::Failed) { |e|
      expect(e.message).to eq("github PUT /m returned HTTP 422: Validation Failed: bad: missing: plain")
      expect(e.status).to eq(422)
    }
    stub_request(:get, "https://api.github.test/t").to_return(status: 502, body: "<html>bad gateway</html>")
    expect do
      client.get("/t")
    end.to raise_error(described_class::Failed, "github GET /t returned HTTP 502: <html>bad gateway</html>")
    stub_request(:get, "https://api.github.test/s").to_return(status: 500, body: '"oops"')
    expect { client.get("/s") }.to raise_error(described_class::Failed, 'github GET /s returned HTTP 500: "oops"')
  end

  it "refuses a body that is not JSON and reports network errors without the token" do
    stub_request(:get, "https://api.github.test/j").to_return(status: 200, body: "not json")
    expect do
      client.get("/j")
    end.to raise_error(Fleet::MCP::Github::Error, "github GET /j returned a body that is not JSON")
    stub_request(:get, "https://api.github.test/n").to_raise(Errno::ECONNREFUSED)
    expect { client.get("/n") }.to raise_error(Fleet::MCP::Github::Error, "github GET /n failed: Errno::ECONNREFUSED")
  end
end
