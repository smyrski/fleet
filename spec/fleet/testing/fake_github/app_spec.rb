# typed: false
# frozen_string_literal: true

require "rack/mock"
require "fleet/testing/fake_github"

RSpec.describe Fleet::Testing::FakeGithub::App do
  let(:key) { OpenSSL::PKey::RSA.new(2048) }
  let(:now) { [1_800_000_000_000] }
  let(:app) do
    described_class.new(public_key: key.public_key, app_id: "42", installations: { "org" => 7 },
                        clock: -> { now.first })
  end
  let(:client) { Rack::MockRequest.new(app) }
  let(:jwt) { Fleet::GithubApp::Jwt.encode(app_id: "42", key: key, now_ms: now.first) }

  define_method(:as_app) { |token = jwt| { "HTTP_AUTHORIZATION" => "Bearer #{token}" } }
  define_method(:as_token) { |token| { "HTTP_AUTHORIZATION" => "token #{token}" } }
  define_method(:body) { |response| JSON.parse(response.body) }
  define_method(:mint) do |payload = { repositories: ["api"], permissions: { contents: "read" } }|
    client.post("/app/installations/7/access_tokens", input: payload.to_json, **as_app)
  end

  it "finds the owner's installation for the app only" do
    expect(body(client.get("/repos/org/api/installation",
                           **as_app))).to eq("id" => 7, "account" => { "login" => "org" })
    expect(client.get("/repos/other/api/installation", **as_app).status).to eq(404)
    expect(client.get("/repos/org/api/installation").status).to eq(401)
    other_app = Fleet::GithubApp::Jwt.encode(app_id: "43", key: key, now_ms: now.first)
    expect(client.get("/repos/org/api/installation", **as_app(other_app)).status).to eq(401)
  end

  it "mints a token with exactly the requested scope and records it without the value" do
    response = mint
    expect(response.status).to eq(201)
    minted = body(response)
    expect(minted).to include("expires_at" => "2027-01-15T09:00:00Z", "permissions" => { "contents" => "read" },
                              "repositories" => [{ "name" => "api", "full_name" => "org/api" }])
    expect(minted["token"]).to start_with("ghs_fake")
    expect(app.tokens).to eq([{ "seq" => 1, "installation_id" => 7, "repositories" => ["api"],
                                "permissions" => { "contents" => "read" },
                                "sha256" => Digest::SHA256.hexdigest(minted["token"]), "revoked" => false }])
    expect(body(client.get("/_fake/tokens"))["tokens"].size).to eq(1)
  end

  it "requires named repositories and permissions, a known installation and JSON" do
    expect(mint({ permissions: { contents: "read" } }).status).to eq(422)
    expect(mint({ repositories: ["api"] }).status).to eq(422)
    expect(client.post("/app/installations/8/access_tokens", input: "{}", **as_app).status).to eq(404)
    expect(client.post("/app/installations/7/access_tokens", input: "{", **as_app).status).to eq(400)
  end

  it "lists a live token's repositories and revokes it once" do
    token = body(mint)["token"]
    expect(body(client.get("/installation/repositories", **as_token(token))))
      .to eq("total_count" => 1, "repositories" => [{ "name" => "api", "full_name" => "org/api" }])
    expect(client.delete("/installation/token", **as_token(token)).status).to eq(204)
    expect(client.delete("/installation/token", **as_token(token)).status).to eq(401)
    expect(client.get("/installation/repositories", **as_token(token)).status).to eq(401)
    expect(client.get("/installation/repositories", **as_app).status).to eq(401)
    expect(app.tokens.first["revoked"]).to be(true)
  end

  it "tells a REST fake what a live token covers, by either Authorization scheme" do
    token = body(mint)["token"]
    scope = { "repositories" => ["api"], "permissions" => { "contents" => "read" } }
    expect([app.scope_of("token #{token}"), app.scope_of("Bearer #{token}")]).to eq([scope, scope])
    expect(app.scope_of("Bearer nope")).to be_nil
    client.delete("/installation/token", **as_token(token))
    expect(app.scope_of("token #{token}")).to be_nil
  end

  it "expires tokens after an hour" do
    token = body(mint)["token"]
    now[0] += 3_600_000
    expect(client.get("/installation/repositories", **as_token(token)).status).to eq(401)
  end

  it "resets, reports health, and answers 404 elsewhere" do
    mint
    expect(body(client.post("/_fake/reset"))).to eq("reset" => true)
    expect(app.tokens).to eq([])
    expect(body(client.get("/_fake/health"))).to eq("ok" => true)
    expect(client.get("/nope").status).to eq(404)
  end
end
