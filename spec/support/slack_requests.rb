# typed: false
# frozen_string_literal: true

require "support/gateway_requests"
require "support/slack_helpers"

# The gateway runtime plus the Slack app: a configured signing secret, a Web API client
# double (no network), an agent with a `slack` trigger, and signed request helpers.
RSpec.shared_context "with the Slack app" do
  include_context "with the gateway runtime"

  let(:signing_secret) { "slack-signing-secret" }
  let(:slack) { instance_double(Fleet::Control::Slack::Client) }
  let(:slack_posts) { [] }
  let(:ephemerals) { [] }
  let(:slack_config) { Fleet::Gateway::Slack::Config.new(signing_secret: signing_secret, bot_token: "xoxb-1") }
  let(:plan_approvers) { ["@payments-oncall"] }

  before do
    Fleet::Gateway::Slack::Runtime.reset!
    Fleet::Gateway::Slack::Runtime.config = slack_config
    Fleet::Gateway::Slack::Runtime.client = slack
    allow(slack).to receive(:post_message) do |**args|
      slack_posts << args
      { "channel" => args[:channel], "ts" => "200.#{slack_posts.size}" }
    end
    allow(slack).to receive(:post_ephemeral) { |**args| ephemerals << args }
    allow(slack).to receive(:update_message)
    groups = [{ "id" => "S1", "handle" => "payments-oncall", "users" => ["U0ONCALL"] }]
    allow(slack).to receive_messages(channel_name: "#payments-oncall", usergroups: groups)
  end

  after { Fleet::Gateway::Slack::Runtime.reset! }

  define_method(:register_slack_agent) do |triggers: nil|
    plan = Factories.run_plan(approvals: Fleet::Contracts::ApprovalSpec.new(approvers: plan_approvers))
    triggers ||= [{ "type" => "slack", "mention" => "triage", "channels" => ["#payments-oncall"] }]
    store.register_agent_version(
      Fleet::Registry::AgentVersionRecord.new(team: "payments", name: "k8s-alert-triage", bundle_hash: "sha256:abc",
                                              bundle_uri: "payments/k8s-alert-triage.tar", plan: plan,
                                              triggers: triggers, created_at: "2026-10-31T00:00:00Z")
    )
  end

  define_method(:slack_headers) do |body, timestamp: Time.now.to_i.to_s, secret: signing_secret|
    { "X-Slack-Request-Timestamp" => timestamp,
      "X-Slack-Signature" => Fleet::Gateway::Slack::Signature.sign(secret: secret, timestamp: timestamp, body: body) }
  end

  define_method(:post_slack_json) do |path, payload, **options|
    body = payload.is_a?(String) ? payload : JSON.generate(payload)
    post path, params: body, headers: { "CONTENT_TYPE" => "application/json" }.merge(slack_headers(body, **options))
  end

  define_method(:post_slack_form) do |path, fields, **options|
    body = URI.encode_www_form(fields)
    post path, params: body,
               headers: { "CONTENT_TYPE" => "application/x-www-form-urlencoded" }.merge(slack_headers(body, **options))
  end
end
