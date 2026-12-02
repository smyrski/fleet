# typed: false
# frozen_string_literal: true

require "fleet/control/slack/client"

RSpec.describe Fleet::Control::Slack::Client do
  subject(:client) { described_class.new(token: "xoxb-secret") }

  let(:api) { "https://slack.com/api" }

  define_method(:stub_api) do |method, body, status: 200|
    stub_request(:post, "#{api}/#{method}")
      .with(headers: { "Authorization" => "Bearer xoxb-secret", "Content-Type" => "application/x-www-form-urlencoded" })
      .to_return(status: status, body: body.is_a?(String) ? body : JSON.generate(body))
  end

  define_method(:form) { |request| URI.decode_www_form(request.body).to_h }

  it "never shows the token" do
    expect(client.inspect).to eq("#<Fleet::Control::Slack::Client base_url=https://slack.com/api token=[REDACTED]>")
    expect(client.to_s).not_to include("xoxb")
  end

  it "posts messages into a thread with JSON-encoded blocks" do
    stub_api("chat.postMessage", { "ok" => true, "channel" => "C1", "ts" => "1.2" })
    url = "#{api}/chat.postMessage"
    out = client.post_message(channel: "#ops", text: "hi", thread_ts: "1.0", blocks: [{ "type" => "divider" }])
    expect(out).to eq("channel" => "C1", "ts" => "1.2")
    expect(a_request(:post, url).with do |r|
      form(r) == { "channel" => "#ops", "text" => "hi", "thread_ts" => "1.0",
                   "blocks" => '[{"type":"divider"}]' }
    end).to have_been_made
  end

  it "posts a bare channel message without thread or blocks" do
    stub_api("chat.postMessage", { "ok" => true, "channel" => "C1", "ts" => "1.2" })
    url = "#{api}/chat.postMessage"
    client.post_message(channel: "C1", text: "hi")
    expect(a_request(:post, url).with { |r| form(r) == { "channel" => "C1", "text" => "hi" } }).to have_been_made
  end

  it "updates a message, clearing blocks unless given" do
    stub_api("chat.update", { "ok" => true, "channel" => "C1", "ts" => "1.2" })
    url = "#{api}/chat.update"
    expect(client.update_message(channel: "C1", message_ts: "1.2", text: "new")).to eq("channel" => "C1", "ts" => "1.2")
    expect(a_request(:post, url).with { |r| form(r)["blocks"] == "[]" && form(r)["ts"] == "1.2" }).to have_been_made
    client.update_message(channel: "C1", message_ts: "1.2", text: "new", blocks: [{ "type" => "divider" }])
    expect(a_request(:post, url).with { |r| form(r)["blocks"] == '[{"type":"divider"}]' }).to have_been_made
  end

  it "posts ephemeral notes with and without a thread" do
    stub_api("chat.postEphemeral", { "ok" => true })
    url = "#{api}/chat.postEphemeral"
    client.post_ephemeral(channel: "C1", user: "U1", text: "no", thread_ts: "1.0")
    client.post_ephemeral(channel: "C1", user: "U1", text: "no")
    expect(a_request(:post, url).with { |r| form(r)["thread_ts"] == "1.0" }).to have_been_made
    expect(a_request(:post, url).with { |r| !form(r).key?("thread_ts") }).to have_been_made
  end

  it "opens a modal for an interaction's trigger id and returns the view id" do
    stub_api("views.open", { "ok" => true, "view" => { "id" => "V1" } })
    url = "#{api}/views.open"
    expect(client.open_view(trigger_id: "1.2.abc", view: { "type" => "modal" })).to eq("V1")
    expect(a_request(:post, url).with do |r|
      form(r) == { "trigger_id" => "1.2.abc", "view" => '{"type":"modal"}' }
    end).to have_been_made
  end

  it "lists user groups with their members" do
    stub_api("usergroups.list", { "ok" => true, "usergroups" => [{ "id" => "S1", "handle" => "oncall",
                                                                   "users" => %w[U1 U2] }, { "id" => "S2" }] })
    expect(client.usergroups).to eq([{ "id" => "S1", "handle" => "oncall", "users" => %w[U1 U2] },
                                     { "id" => "S2", "handle" => "", "users" => [] }])
  end

  it "resolves channel names and answers nil when Slack does not know the channel" do
    stub_api("conversations.info", { "ok" => true, "channel" => { "name" => "ops" } })
    expect(client.channel_name("C1")).to eq("#ops")
    stub_api("conversations.info", { "ok" => true, "channel" => {} })
    expect(client.channel_name("C1")).to be_nil
    stub_api("conversations.info", { "ok" => false, "error" => "channel_not_found" })
    expect(client.channel_name("C1")).to be_nil
  end

  it "raises with Slack's error code, the HTTP status, or a parse failure, never the token" do
    stub_api("chat.postMessage", { "ok" => false, "error" => "not_in_channel" })
    expect { client.post_message(channel: "C1", text: "x") }
      .to raise_error(described_class::Error, "chat.postMessage: not_in_channel")
    stub_api("chat.postMessage", { "ok" => false })
    expect { client.post_message(channel: "C1", text: "x") }.to raise_error(described_class::Error, /not ok/)
    stub_api("chat.postMessage", "[]")
    expect { client.post_message(channel: "C1", text: "x") }.to raise_error(described_class::Error, /not ok/)
    stub_api("chat.postMessage", "nope")
    expect { client.post_message(channel: "C1", text: "x") }.to raise_error(described_class::Error, /invalid JSON/)
    stub_api("chat.postMessage", "", status: 500)
    expect do
      client.post_message(channel: "C1", text: "x")
    end.to raise_error(described_class::Error, "chat.postMessage: HTTP 500")
  end

  it "talks plain HTTP to a non-TLS base URL" do
    local = described_class.new(token: "t", base_url: "http://slack.test/api", timeout_ms: 100)
    stub_request(:post, "http://slack.test/api/auth.test").to_return(body: '{"ok":true}')
    expect(local.call("auth.test", {})).to eq("ok" => true)
  end
end
