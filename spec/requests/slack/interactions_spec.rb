# typed: false
# frozen_string_literal: true

require "support/slack_requests"

RSpec.describe "POST /slack/interactions", type: :request do
  include_context "with the Slack app"

  let(:expires_at) { (Time.now.utc + 1800).iso8601 }
  let(:request_approvers) { ["@payments-oncall", "U0LEAD"] }
  let(:run_id) { start_run }
  let(:approval) do
    SlackHelpers.approval_request(run_id: run_id, approvers: request_approvers, expires_at: expires_at)
  end

  # A run started through the API, so its row names the workflow, and past `pending`.
  define_method(:start_run) do
    register_slack_agent
    stub_start
    post_json "/api/runs", { "team" => "payments", "agent" => "k8s-alert-triage", "dedupe_key" => "k" }.to_json,
              bearer("api-secret")
    store.update_run(json["run_id"], { status: "running" })
    json["run_id"]
  end

  define_method(:record_request) do |request = approval|
    store.record_approval(Fleet::Registry::ApprovalRecord.new(request: request, created_at: "2026-10-31T00:00:00Z"))
  end

  define_method(:click) do |action_id, user: "U0ONCALL", container: nil, trigger_id: nil|
    container ||= { "type" => "message", "channel_id" => "C0123", "message_ts" => "300.1", "thread_ts" => "100.1" }
    payload = { "type" => "block_actions", "user" => { "id" => user }, "container" => container,
                "trigger_id" => trigger_id,
                "actions" => [{ "action_id" => action_id, "block_id" => "fleet_approval" }] }
    post_slack_form "/slack/interactions", { "payload" => JSON.generate(payload.compact) }
  end

  define_method(:last_note) { ephemerals.last[:text] }

  it "signals approve from a member of the request's approver group and rewrites the message" do
    record_request
    stub_signal
    click("approve:apr_1")
    expect(response).to have_http_status(:ok)
    expect(handle).to have_received(:signal)
      .with("approval", { "request_id" => "apr_1", "approved" => true, "approver" => "U0ONCALL" })
    decision = Fleet::Contracts::ApprovalDecision.new(request_id: "apr_1", approved: true, approver: "U0ONCALL")
    expect(slack).to have_received(:update_message)
      .with(channel: "C0123", message_ts: "300.1", text: Fleet::Control::Slack::Blocks.decided_text(approval, decision),
            blocks: Fleet::Control::Slack::Blocks.decided(approval, decision))
    audit = store.audit_for_run(run_id).find { |e| e.kind == "slack.approval_decided" }
    expect(audit.detail).to eq("request_id" => "apr_1", "approved" => true, "delivered" => true)
    expect(audit.actor).to eq("user:U0ONCALL")
  end

  it "signals deny from an approver named by user id, reading the legacy channel/message fields" do
    record_request
    stub_signal
    payload = { "type" => "block_actions", "user" => { "id" => "U0LEAD" }, "channel" => { "id" => "C0123" },
                "message" => { "ts" => "300.1" }, "actions" => [{ "action_id" => "deny:apr_1" }] }
    post_slack_form "/slack/interactions", { "payload" => JSON.generate(payload) }
    expect(handle).to have_received(:signal).with("approval",
                                                  hash_including("approved" => false, "approver" => "U0LEAD"))
    expect(slack).to have_received(:update_message).with(hash_including(channel: "C0123", message_ts: "300.1"))
  end

  it "refuses users who are not approvers without signaling" do
    record_request
    stub_signal
    click("approve:apr_1", user: "U0STRANGER")
    expect(handle).not_to have_received(:signal)
    expect(ephemerals.last).to include(channel: "C0123", user: "U0STRANGER", thread_ts: "100.1")
    expect(last_note).to eq("You are not an approver for `apr_1`. Approvers: @payments-oncall, <@U0LEAD>.")
  end

  context "when the request names no approvers" do
    let(:request_approvers) { [] }

    it "lets only the user who started the run from Slack decide" do
      record_request
      Fleet::Control::Slack::Threads.record_thread(store, run_id: run_id, conversation: SlackHelpers.thread,
                                                          caller: "U0STARTER", now: "2026-10-31T00:00:00Z")
      stub_signal
      click("approve:apr_1", user: "U0ONCALL")
      expect(handle).not_to have_received(:signal)
      click("approve:apr_1", user: "U0STARTER")
      expect(handle).to have_received(:signal).once
    end
  end

  it "answers unknown, decided, and expired requests without signaling" do
    stub_signal
    click("approve:apr_9")
    expect(last_note).to eq("Unknown approval request `apr_9`.")

    decision = Fleet::Contracts::ApprovalDecision.new(request_id: "apr_1", approved: false, approver: "U0LEAD")
    store.record_approval(Fleet::Registry::ApprovalRecord.new(request: approval, decision: decision, created_at: "x"))
    click("approve:apr_1")
    expect(last_note).to eq("Request `apr_1` was already decided by <@U0LEAD>.")

    record_request(SlackHelpers.approval_request(id: "apr_2", run_id: run_id, approvers: ["U0LEAD"],
                                                 expires_at: "2026-10-31T00:00:00Z"))
    click("approve:apr_2", user: "U0LEAD")
    expect(last_note).to eq("Request `apr_2` expired at 2026-10-31T00:00:00Z.")
    expect(handle).not_to have_received(:signal)
  end

  it "sends notes outside a thread, and none without a channel" do
    click("approve:apr_9", container: { "type" => "message", "channel_id" => "C0123" })
    expect(ephemerals.last).to include(channel: "C0123", thread_ts: nil)
    click("approve:apr_9", container: { "type" => "view" })
    expect(ephemerals.size).to eq(1)
  end

  it "tells the approver when the run already ended and keeps the buttons" do
    record_request
    stub_signal(delivered: false)
    click("approve:apr_1")
    expect(last_note).to eq("Run `#{run_id}` is no longer running.")
    expect(slack).not_to have_received(:update_message)
  end

  it "does not signal when the run has no workflow" do
    store.create_run(Factories.run_record(run_id: "run_manual"))
    record_request(SlackHelpers.approval_request(run_id: "run_manual", approvers: ["U0ONCALL"], expires_at: expires_at))
    click("approve:apr_1")
    expect(last_note).to eq("Run `run_manual` is no longer running.")
  end

  it "logs a failed message update and skips it without a message reference" do
    record_request
    stub_signal
    allow(slack).to receive(:update_message).and_raise(Fleet::Control::Slack::Client::Error, "chat.update: nope")
    click("approve:apr_1")
    expect(response).to have_http_status(:ok)
    click("approve:apr_1", container: { "type" => "view" })
    expect(slack).to have_received(:update_message).once
    expect(ephemerals).to eq([])
  end

  describe "approvals the OpenAPPA authority opened" do
    let(:appa_id) { "#{run_id}:appa:appa_0123456789abcdef" }
    let(:appa_request) do
      SlackHelpers.approval_request(id: appa_id, run_id: run_id, approvers: request_approvers, expires_at: expires_at,
                                    reason: "OpenAPPA asks the fleet-approval authority: needs trusted data")
    end

    it "records the decision in the registry, then signals the workflow waiting on it" do
      record_request(appa_request)
      stub_signal
      click("approve:#{appa_id}")
      decision = store.find_approval(appa_id).decision
      expect(decision.to_h).to eq("request_id" => appa_id, "approved" => true, "approver" => "U0ONCALL")
      expect(handle).to have_received(:signal).with("approval", decision.to_h).once
      decided = store.audit_for_run(run_id).find { |e| e.kind == "approval.decided" }
      expect([decided.actor, decided.detail["source"]]).to eq(%w[U0ONCALL appa])
      clicked = store.audit_for_run(run_id).find { |e| e.kind == "slack.approval_decided" }
      expect(clicked.detail).to eq("request_id" => appa_id, "approved" => true, "delivered" => true)
      blocks = Fleet::Control::Slack::Blocks
      expect(slack).to have_received(:update_message)
        .with(channel: "C0123", message_ts: "300.1", text: blocks.decided_text(appa_request, decision),
              blocks: blocks.decided(appa_request, decision))

      # A late or repeated click is answered like a workflow approval's.
      click("deny:#{appa_id}", user: "U0LEAD")
      expect(last_note).to eq("Request `#{appa_id}` was already decided by <@U0ONCALL>.")
      expect(store.find_approval(appa_id).decision.approved).to be(true)
    end

    it "records a decision even once the run's workflow is gone, and refuses non-approvers and late clicks" do
      record_request(appa_request)
      store.update_run(run_id, { status: "succeeded" })
      click("approve:#{appa_id}", user: "U0STRANGER")
      expect(last_note).to start_with("You are not an approver for `#{appa_id}`.")
      expired = SlackHelpers.approval_request(id: "#{run_id}:appa:old", run_id: run_id, approvers: ["U0LEAD"],
                                              expires_at: "2026-10-31T00:00:00Z")
      record_request(expired)
      click("approve:#{run_id}:appa:old", user: "U0LEAD")
      expect(last_note).to eq("Request `#{run_id}:appa:old` expired at 2026-10-31T00:00:00Z.")
      click("deny:#{appa_id}", user: "U0LEAD")
      expect(store.find_approval(appa_id).decision.to_h).to include("approved" => false, "approver" => "U0LEAD")
    end

    it "tells the clicker when another replica recorded a different decision first" do
      record_request(appa_request)
      allow(Fleet::Gateway::Runtime.authority).to receive(:record_decision)
        .and_raise(Fleet::Gateway::HttpError.new(409, "approval #{appa_id} already decided by U0LEAD"))
      click("approve:#{appa_id}")
      expect(last_note).to eq("Request `#{appa_id}` was not decided: approval #{appa_id} already decided by U0LEAD.")
      expect(store.audit_for_run(run_id).map(&:kind)).not_to include("slack.approval_decided")
      expect(slack).not_to have_received(:update_message)
    end
  end

  describe "View details" do
    let(:view) { {} }

    before { allow(slack).to receive(:open_view) { |trigger_id:, view:| self.view.merge!(trigger_id => view) && "V1" } }

    it "opens a modal with the arguments, the recorded policy decision, the tool's risk and the credential" do
      decision = Fleet::Contracts::PolicyDecision.new(action: "require_approval", source: "yaml", reason: "destructive")
      store.record_tool_call(Fleet::Registry::ToolCallRecord.new(
                               run_id: run_id, turn: 3, call: approval.call, idempotency_key: approval.id,
                               status: "awaiting_approval", decision: decision, created_at: "2026-10-31T00:00:00Z"
                             ))
      record_request
      click("details:apr_1", user: "U0STRANGER", trigger_id: "13345224609.738474920.8088930838d88f008e0")
      expect(view.keys).to eq(["13345224609.738474920.8088930838d88f008e0"])
      expect(view.values.first)
        .to eq(Fleet::Control::Slack::Blocks.details(approval, policy: decision, risk: nil))
      expect(ephemerals).to eq([])
    end

    it "shows the tool's risk from the run's plan and OpenAPPA's requirement for an authority request" do
      appa = SlackHelpers.approval_request(id: "#{run_id}:appa:appa_1", run_id: run_id, expires_at: expires_at,
                                           call: Fleet::Contracts::ToolCall.new(id: "appa_1", name: "loki__query"))
      record_request(appa)
      click("details:#{appa.id}", trigger_id: "T1")
      policy = Fleet::Contracts::PolicyDecision.new(action: "require_approval", source: "appa", reason: appa.reason)
      expect(view["T1"]).to eq(Fleet::Control::Slack::Blocks.details(appa, policy: policy, risk: "read"))
    end

    it "answers an unknown request, skips a click without a trigger id, and logs a failed views.open" do
      click("details:apr_9", trigger_id: "T1")
      expect(last_note).to eq("Unknown approval request `apr_9`.")
      record_request
      click("details:apr_1")
      expect(slack).not_to have_received(:open_view)
      allow(slack).to receive(:open_view).and_raise(Fleet::Control::Slack::Client::Error,
                                                    "views.open: expired_trigger_id")
      click("details:apr_1", trigger_id: "T2")
      expect(response).to have_http_status(:ok)
      store.create_run(Factories.run_record(run_id: "run_gone", bundle_hash: "sha256:gone"))
      record_request(SlackHelpers.approval_request(id: "apr_gone", run_id: "run_gone", expires_at: expires_at))
      allow(slack).to receive(:open_view).and_return("V2")
      click("details:apr_gone", trigger_id: "T3")
      expect(slack).to have_received(:open_view).with(trigger_id: "T3", view: hash_including("type" => "modal"))
    end
  end

  it "ignores foreign actions and payload types, and needs a payload field" do
    stub_signal
    click("view:apr_1")
    post_slack_form "/slack/interactions", { "payload" => JSON.generate({ "type" => "view_submission" }) }
    post_slack_form "/slack/interactions", { "payload" => JSON.generate({ "type" => "block_actions",
                                                                          "actions" => ["x"] }) }
    expect(response).to have_http_status(:ok)
    expect(handle).not_to have_received(:signal)
    post_slack_form "/slack/interactions", { "other" => "x" }
    expect(response).to have_http_status(:bad_request)
    expect(json).to eq("error" => "payload is required")
  end
end
