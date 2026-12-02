# typed: false
# frozen_string_literal: true

require "json"
require "rack/mock"
require "fleet/testing/fake_slack"

RSpec.describe Fleet::Testing::FakeSlack::App do
  subject(:app) { described_class.new(usergroups: [{ "id" => "S1", "handle" => "oncall", "users" => ["U1"] }]) }

  define_method(:request) do |method, path, input: "", headers: {}|
    env = Rack::MockRequest.env_for(path, method: method, input: input).merge(headers)
    status, _headers, chunks = app.call(env)
    [status, JSON.parse(chunks.join)]
  end

  define_method(:slack) do |name, params = {}, token: "xoxb-1"|
    headers = token ? { "HTTP_AUTHORIZATION" => "Bearer #{token}" } : {}
    request("POST", "/api/#{name}", input: URI.encode_www_form(params), headers: headers).last
  end

  it "posts messages with stable channel ids and increasing timestamps, and records every call" do
    first = slack("chat.postMessage", { "channel" => "#e2e-slack", "text" => "hi",
                                        "blocks" => '[{"type":"divider"}]' })
    expect(first).to eq("ok" => true, "channel" => "CE2ESLACK", "ts" => "1767225600.000001",
                        "message" => { "text" => "hi", "ts" => "1767225600.000001" })
    reply = slack("chat.postMessage", { "channel" => "CE2ESLACK", "text" => "r", "thread_ts" => first["ts"] })
    expect(reply["ts"]).to eq("1767225600.000002")
    expect(reply.dig("message", "thread_ts")).to eq(first["ts"])

    calls = app.calls
    expect(calls.first).to eq("seq" => 1, "method" => "chat.postMessage", "authorized" => true,
                              "params" => { "channel" => "#e2e-slack", "text" => "hi",
                                            "blocks" => [{ "type" => "divider" }] }, "response" => first)
    expect(calls.size).to eq(2)
  end

  it "answers the other Web API methods the Fleet client uses" do
    slack("chat.postMessage", { "channel" => "#ops", "text" => "x" })
    expect(slack("chat.update", { "channel" => "COPS", "ts" => "1.2", "blocks" => "not json" }))
      .to eq("ok" => true, "channel" => "COPS", "ts" => "1.2")
    expect(app.calls.last.dig("params", "blocks")).to eq("not json")
    expect(slack("chat.postEphemeral", { "channel" => "COPS", "user" => "U1", "text" => "x" }))
      .to eq("ok" => true, "message_ts" => "1767225600.000002")
    expect(slack("usergroups.list")["usergroups"]).to eq([{ "id" => "S1", "handle" => "oncall", "users" => ["U1"] }])
    expect(slack("conversations.info", { "channel" => "COPS" }))
      .to eq("ok" => true, "channel" => { "id" => "COPS", "name" => "ops" })
    expect(slack("conversations.info", { "channel" => "CNOPE" })).to eq("ok" => false, "error" => "channel_not_found")
    expect(slack("auth.test")).to eq("ok" => true, "user_id" => "U_FLEETBOT")
    expect(slack("files.upload")).to eq("ok" => false, "error" => "unknown_method")
  end

  it "opens modals for a trigger id and refuses anything else, without moving message timestamps" do
    view = { "type" => "modal", "title" => { "type" => "plain_text", "text" => "Details" } }
    opened = slack("views.open", { "trigger_id" => "1.2.abc", "view" => JSON.generate(view) })
    expect(opened).to eq("ok" => true, "view" => view.merge("id" => "V1"))
    expect(app.calls.last["params"]).to eq("trigger_id" => "1.2.abc", "view" => view)
    expect(slack("views.open", { "trigger_id" => "1.2.abc", "view" => JSON.generate(view) }).dig("view", "id"))
      .to eq("V2")
    expect(slack("views.open", { "view" => JSON.generate(view) }))
      .to eq("ok" => false, "error" => "invalid_trigger_id")
    expect(slack("views.open", { "trigger_id" => "t", "view" => '{"type":"home"}' }))
      .to eq("ok" => false, "error" => "invalid_arguments")
    expect(slack("views.open", { "trigger_id" => "t", "view" => "nope" }))
      .to eq("ok" => false, "error" => "invalid_arguments")
    expect(slack("chat.postMessage", { "channel" => "#ops", "text" => "x" })["ts"]).to eq("1767225600.000001")
    app.reset
    expect(slack("views.open", { "trigger_id" => "t", "view" => JSON.generate(view) }).dig("view", "id")).to eq("V1")
  end

  it "refuses calls without a bearer token but still records them" do
    expect(slack("auth.test", token: nil)).to eq("ok" => false, "error" => "not_authed")
    expect(app.calls.last["authorized"]).to be(false)
  end

  it "tolerates missing input" do
    env = Rack::MockRequest.env_for("/api/auth.test", method: "POST").merge("HTTP_AUTHORIZATION" => "Bearer t")
    env.delete("rack.input")
    expect(app.call(env).first).to eq(200)
  end

  it "serves the control endpoints" do
    slack("auth.test")
    expect(request("GET", "/_fake/health")).to eq([200, { "ok" => true, "calls" => 1 }])
    expect(request("GET", "/_fake/calls").last["calls"].size).to eq(1)
    expect(request("PUT", "/_fake/usergroups", input: '[{"id":"S2","handle":"h","users":["U2"]}]'))
      .to eq([200, { "usergroups" => 1 }])
    expect(slack("usergroups.list")["usergroups"].first["handle"]).to eq("h")
    expect(request("PUT", "/_fake/usergroups", input: "{}")).to eq([422, { "error" => "usergroups must be a list" }])
    expect(request("PUT", "/_fake/usergroups", input: "{").first).to eq(422)
    expect(request("POST", "/_fake/reset")).to eq([200, { "reset" => true }])
    expect(app.calls).to eq([])
    expect(slack("chat.postMessage", { "channel" => "#ops" })["ts"]).to eq("1767225600.000001")
  end

  it "404s unknown routes" do
    expect(request("GET", "/_fake/nope")).to eq([404, { "error" => "fake-slack: no route for GET /_fake/nope" }])
    expect(request("GET", "/api/auth.test")).to eq([404, { "ok" => false, "error" => "unknown_route" }])
    expect(request("POST", "/elsewhere").first).to eq(404)
  end

  it "defaults to no user groups" do
    stub = described_class.new
    env = Rack::MockRequest.env_for("/api/usergroups.list", method: "POST", input: "")
    status, _headers, chunks = stub.call(env.merge("HTTP_AUTHORIZATION" => "Bearer t"))
    expect([status, JSON.parse(chunks.join)["usergroups"]]).to eq([200, []])
  end
end
