# typed: false
# frozen_string_literal: true

require "json"
require "rack"
require "rack/mock"
require "aws-sdk-core"
require "fleet/testing/fake_sts"

RSpec.describe Fleet::Testing::FakeSts::App do
  subject(:app) { described_class.new(token: "good-token", duration_ms: 60_000, clock: -> { now }) }

  let(:now) { 1_767_225_600_000 }
  let(:role) { "arn:aws:iam::111122223333:role/fleet-brain" }
  let(:params) do
    { "Action" => "AssumeRoleWithWebIdentity", "Version" => "2011-06-15", "RoleArn" => role,
      "RoleSessionName" => "fleet-brain-pod", "WebIdentityToken" => "good-token" }
  end

  define_method(:request) do |method, path, input: ""|
    status, headers, chunks = app.call(Rack::MockRequest.env_for(path, method: method, input: input))
    [status, headers["content-type"], chunks.join]
  end

  define_method(:assume) do |overrides = {}|
    request("POST", "/", input: URI.encode_www_form(params.merge(overrides)))
  end

  it "issues fresh credentials per call and logs each without secrets" do
    status, type, body = assume
    expect([status, type]).to eq([200, "text/xml"])
    expect(body).to include("<AccessKeyId>ASIAFAKE000000000001</AccessKeyId>",
                            "<Expiration>2026-01-01T00:01:00.000Z</Expiration>",
                            "<Arn>arn:aws:sts::111122223333:assumed-role/fleet-brain/fleet-brain-pod</Arn>")
    expect(assume[2]).to include("ASIAFAKE000000000002")
    expect(app.calls).to eq([1, 2].map do |n|
      { "seq" => n, "action" => "AssumeRoleWithWebIdentity", "role_arn" => role,
        "role_session_name" => "fleet-brain-pod", "status" => 200, "access_key_id" => format("ASIAFAKE%012d", n),
        "issued_at_ms" => now, "expires_at_ms" => now + 60_000 }
    end)
  end

  it "rejects other actions, bad role ARNs, missing session names and wrong tokens the way STS does" do
    expect(assume("Action" => "DecodeAuthorizationMessage")[0, 1]).to eq([400])
    expect(assume("Action" => "DecodeAuthorizationMessage")[2]).to include("<Code>InvalidAction</Code>")
    expect(assume("RoleArn" => "arn:aws:iam::1:user/x")[2]).to include("<Code>ValidationError</Code>")
    expect(assume("RoleSessionName" => "")[2]).to include("RoleSessionName is required")
    expect(assume("WebIdentityToken" => "bad")[2]).to include("<Code>InvalidIdentityToken</Code>")
    expect(assume("WebIdentityToken" => "")[2]).to include("<Code>InvalidIdentityToken</Code>")
    expect(app.calls.map { |c| [c["status"], c["error"]] }).to eq(
      [[400, "InvalidAction"], [400, "InvalidAction"], [400, "ValidationError"], [400, "ValidationError"],
       [400, "InvalidIdentityToken"], [400, "InvalidIdentityToken"]]
    )
  end

  it "accepts any non-empty token when none is configured, and escapes what it echoes" do
    open_app = described_class.new
    env = Rack::MockRequest.env_for("/", method: "POST",
                                         input: URI.encode_www_form(params.merge("WebIdentityToken" => "x",
                                                                                 "RoleSessionName" => "a<b")))
    status, _headers, chunks = open_app.call(env)
    expect(status).to eq(200)
    expect(chunks.join).to include("fleet-brain/a&lt;b</Arn>")
  end

  it "changes the lifetime of credentials issued afterwards through the config endpoint" do
    expect(request("PUT", "/_fake/config", input: '{"duration_ms":4000}')[0]).to eq(200)
    assume
    expect(app.calls.last["expires_at_ms"]).to eq(now + 4000)
    expect(request("PUT", "/_fake/config", input: '{"duration_ms":0}')[0]).to eq(422)
    expect(request("PUT", "/_fake/config", input: "[]")[0]).to eq(422)
    expect(request("PUT", "/_fake/config", input: "nope")[0]).to eq(422)
  end

  it "serves its log, health and reset, and 404s anything else" do
    assume
    expect(JSON.parse(request("GET", "/_fake/calls")[2])["calls"].size).to eq(1)
    expect(JSON.parse(request("GET", "/_fake/health")[2])).to eq("ok" => true, "calls" => 1)
    expect(request("POST", "/_fake/reset")[0]).to eq(200)
    expect(app.calls).to eq([])
    expect(request("GET", "/_fake/other")[0]).to eq(404)
    expect(request("GET", "/")[2]).to include("<Code>UnknownOperation</Code>")
    expect(app.call({ "REQUEST_METHOD" => "POST", "PATH_INFO" => "" })[0]).to eq(400)
  end

  it "answers aws-sdk-core's STS client the way STS does" do
    stub_request(:any, /fake-sts\.test/).to_rack(app)
    client = Aws::STS::Client.new(region: "us-east-1", credentials: nil, endpoint: "http://fake-sts.test")
    issued = client.assume_role_with_web_identity(role_arn: role, role_session_name: "s",
                                                  web_identity_token: "good-token").credentials
    expect(issued.access_key_id).to eq("ASIAFAKE000000000001")
    expect(issued.expiration).to eq(Time.at(Rational(now + 60_000, 1000)))
    expect do
      client.assume_role_with_web_identity(role_arn: role, role_session_name: "s", web_identity_token: "bad")
    end.to raise_error(Aws::STS::Errors::ServiceError, /not valid/) { |e| expect(e.code).to eq("InvalidIdentityToken") }
  end

  it "assumes a role for signed callers (Vault's AWS engine) and says whose keys sign a request" do
    stub_request(:any, /fake-sts\.test/).to_rack(app)
    root = Aws::Credentials.new("AKIAVAULTROOT", "root-secret")
    vault = Aws::STS::Client.new(region: "us-east-1", credentials: root, endpoint: "http://fake-sts.test")
    issued = vault.assume_role(role_arn: role, role_session_name: "vault-run", duration_seconds: 900)
    expect(issued.assumed_role_user.arn).to eq("arn:aws:sts::111122223333:assumed-role/fleet-brain/vault-run")
    expect(issued.credentials.expiration).to eq(Time.at(Rational(now + 900_000, 1000)))
    key = issued.credentials.access_key_id
    expect([app.role_of(key), app.role_of("AKIAOTHER")]).to eq([role, nil])
    expect(assume("Action" => "AssumeRole", "WebIdentityToken" => nil)[0]).to eq(200)
    expect(app.calls.last["expires_at_ms"]).to eq(now + 60_000)

    leased = Aws::STS::Client.new(region: "us-east-1", endpoint: "http://fake-sts.test",
                                  credentials: Aws::Credentials.new(key, issued.credentials.secret_access_key,
                                                                    issued.credentials.session_token))
    who = leased.get_caller_identity
    expect([who.account, who.arn]).to eq(["111122223333", issued.assumed_role_user.arn])
    expect { vault.get_caller_identity }
      .to raise_error(Aws::STS::Errors::ServiceError) { |e| expect(e.code).to eq("InvalidClientTokenId") }
    app.add_user("AKIAVAULTROOT", "arn:aws:iam::111122223333:user/vault-root")
    expect(vault.get_caller_identity.to_h)
      .to include(account: "111122223333", arn: "arn:aws:iam::111122223333:user/vault-root",
                  user_id: "AIDAFAKEAKIAVAULTROOT")
    expect(app.calls.select { |c| c["action"] == "GetCallerIdentity" }.map { |c| [c["access_key_id"], c["status"]] })
      .to eq([[key, 200], ["AKIAVAULTROOT", 403], ["AKIAVAULTROOT", 200]])
  end
end
