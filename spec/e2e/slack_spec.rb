# typed: false
# frozen_string_literal: true

require "securerandom"

# The Slack app end to end (design §14): signed requests into the real gateway, the control
# worker's Slack sink posting to the fake Slack Web API, and decisions recorded in Postgres.
# Every lookup from Slack to a run's workflow reads the run row (runs.workflow_id), so the
# examples drop the gateway's trigger_accepted audit event before they act.
RSpec.describe "Slack threads, ask_human, and approvals end to end", :e2e do
  before { deploy_agent("e2e-slack") }

  define_method(:forget_trigger_accepted) do |run_id|
    Registry::AuditEvent.where(run_id: run_id, kind: "trigger_accepted").delete_all
    expect(audit_events(run_id).map(&:kind)).not_to include("trigger_accepted")
  end

  # A mention of the e2e-slack agent in a fresh thread; returns [channel, thread, run id].
  define_method(:mention) do |text, channel: "CE2E#{SecureRandom.hex(3).upcase}"|
    thread = "1767225600.#{SecureRandom.random_number(1_000_000).to_s.rjust(6, '0')}"
    event = { "type" => "app_mention", "user" => "U_STARTER", "channel" => channel, "ts" => thread,
              "text" => "<@U_FLEETBOT> slackecho #{text}" }
    envelope = { "type" => "event_callback", "event_id" => "Ev#{SecureRandom.hex(6)}",
                 "authorizations" => [{ "user_id" => "U_FLEETBOT" }], "event" => event }
    expect(gateway.slack_event(envelope).status).to eq(200)
    started = fake_slack.wait_for("chat.postMessage") { |p| p["thread_ts"] == thread && p["text"].start_with?("Run `") }
    [channel, thread, started["params"]["text"][/Run `([^`]+)`/, 1]]
  end

  define_method(:phase) do |workflow_id|
    temporal.workflow_handle(workflow_id).query("status")["phase"]
  end

  define_method(:wait_for_phase) do |workflow_id, wanted|
    E2E.wait_until(timeout_ms: 60_000, message: "workflow #{workflow_id} to reach #{wanted}") do
      phase(workflow_id) == wanted
    end
  end

  # A block_actions click on the approval message, the way Slack sends it (with the
  # trigger_id a modal needs).
  define_method(:click) do |action_id, message, user:, trigger_id: "#{SecureRandom.random_number(10**10)}.1.abc"|
    gateway.slack_interaction({
                                "type" => "block_actions", "user" => { "id" => user }, "trigger_id" => trigger_id,
                                "container" => { "type" => "message", "channel_id" => message.fetch("channel"),
                                                 "message_ts" => message.fetch("ts") },
                                "actions" => [{ "action_id" => action_id, "block_id" => "fleet_approval",
                                                "type" => "button" }]
                              })
  end

  it "posts an approval with buttons, ignores non-approvers, and resumes on U_APPROVER's click" do
    fake_llm.load("slack_approval")
    reply = gateway.start_run("e2e", "e2e-slack", { "text" => "echo something" }, dedupe_key: SecureRandom.hex(8))
    expect(reply.status).to eq(202)
    run_id = reply.body.fetch("run_id")
    workflow_id = reply.body.fetch("workflow_id")

    wait_for_phase(workflow_id, "waiting_approval")
    request_id = Registry::Approval.where(run_id: run_id).pick(:request_id)
    request = store.find_approval(request_id).request
    expect(request.approvers).to eq(["U_APPROVER"])
    expect(request.call.arguments).to eq("command" => "echo approved-e2e")
    expect(store.find_approval(request.id).decision).to be_nil

    # The run row shows the wait, and the call is on record as waiting on this request
    # (its idempotency key, run:turn:call, is the request id).
    expect(wait_for_run(run_id, status: "waiting_approval", timeout_ms: 30_000).status).to eq("waiting_approval")
    waiting = store.find_tool_call(request.id)
    expect(waiting.to_h).to include("turn" => request.turn, "status" => "awaiting_approval",
                                    "approval_id" => request.id, "call" => request.call.to_h)
    expect(waiting.decision.to_h).to include("action" => "require_approval", "source" => "yaml")

    # The Block Kit message: posted to the plan's output channel, with Approve and Deny.
    posted = fake_slack.wait_for("chat.postMessage") { |p| p["blocks"].is_a?(Array) && p["text"].include?(run_id) }
    expect(posted["params"]["channel"]).to eq("#e2e-slack")
    actions = posted["params"]["blocks"].find { |b| b["type"] == "actions" }
    expect(actions["elements"].pluck("action_id"))
      .to eq(["approve:#{request.id}", "deny:#{request.id}", "details:#{request.id}"])
    message = posted.fetch("response").slice("channel", "ts")
    expect(message["channel"]).to eq("CE2ESLACK")
    forget_trigger_accepted(run_id)

    # Someone who is not an approver: told privately, no signal, the run keeps waiting.
    expect(click("approve:#{request.id}", message, user: "U_RANDOM").status).to eq(200)
    note = fake_slack.wait_for("chat.postEphemeral") { |p| p["user"] == "U_RANDOM" && p["text"].include?(request.id) }
    expect(note["params"]["text"]).to include("You are not an approver for `#{request.id}`")
    expect(phase(workflow_id)).to eq("waiting_approval")
    expect(run_row(run_id).status).to eq("waiting_approval")
    expect(audit_events(run_id).map(&:kind)).not_to include("slack.approval_decided")
    expect(store.find_approval(request.id).decision).to be_nil

    # The approver: the run resumes, runs the command, and succeeds.
    expect(click("approve:#{request.id}", message, user: "U_APPROVER").status).to eq(200)
    outcome = wait_for_workflow(workflow_id)
    expect(outcome["status"]).to eq("succeeded")
    expect(wait_for_run(run_id).status).to eq("succeeded")

    decision = store.find_approval(request.id).decision
    expect(decision.to_h).to include("request_id" => request.id, "approved" => true, "approver" => "U_APPROVER")
    events = audit_events(run_id)
    clicked = events.find { |e| e.kind == "slack.approval_decided" }
    expect(clicked.actor).to eq("user:U_APPROVER")
    expect(clicked.detail).to eq("request_id" => request.id, "approved" => true, "delivered" => true)
    expect(events.find { |e| e.kind == "approval.decided" }.actor).to eq("U_APPROVER")
    expect(transcript(run_id).map(&:content).join).to include("approved-e2e")
    finished = store.find_tool_call(request.id)
    expect(finished.to_h).to include("status" => "finished", "result_status" => "ok", "approval_id" => request.id,
                                     "created_at" => waiting.created_at)
    expect(finished.result_sha256).to match(/\A\h{64}\z/)
    tool_call = events.find { |e| e.kind == "tool_call" }
    expect(tool_call.detail).to include("tool_call_id" => request.call.id, "status" => "finished",
                                        "approval_id" => request.id, "arguments" => request.call.arguments)

    # The buttons are gone from the message, which now names the approver.
    update = fake_slack.wait_for("chat.update") { |p| p["ts"] == message["ts"] }
    expect(update["params"]["channel"]).to eq("CE2ESLACK")
    expect(update["params"]["blocks"].pluck("type")).not_to include("actions")
    expect(update["params"]["text"]).to eq("Approved by U_APPROVER: shell (#{request.id})")

    # The run's final message lands in the thread the approval opened.
    final = fake_slack.wait_for("chat.postMessage") do |p|
      p["thread_ts"] == message["ts"] && p["text"].start_with?("Run ")
    end
    expect(final["params"]["channel"]).to eq("CE2ESLACK")
  end

  it "starts a run from a mention, asks in the thread, and continues on the starter's reply" do
    fake_llm.load("slack_ask_human")
    channel = "CE2EASK"
    thread = "1767225600.#{SecureRandom.random_number(1_000_000).to_s.rjust(6, '0')}"
    mention = { "type" => "app_mention", "user" => "U_STARTER", "channel" => channel, "ts" => thread,
                "text" => "<@U_FLEETBOT> slackecho please check the service" }
    envelope = { "type" => "event_callback", "event_id" => "Ev#{SecureRandom.hex(6)}",
                 "authorizations" => [{ "user_id" => "U_FLEETBOT" }], "event" => mention }
    expect(gateway.slack_event(envelope).status).to eq(200)

    started = fake_slack.wait_for("chat.postMessage") { |p| p["thread_ts"] == thread && p["text"].start_with?("Run `") }
    run_id = started["params"]["text"][/Run `([^`]+)`/, 1]
    run = store.get_run(run_id)
    expect(run.agent.to_s).to eq("e2e/e2e-slack")
    workflow_id = run.workflow_id
    expect([workflow_id, run.workflow_namespace])
      .to eq(["agent:e2e/e2e-slack:slack:#{envelope['event_id']}", "default"])

    # The question goes into the mention's thread, and the workflow waits on a human.
    question = fake_slack.wait_for("chat.postMessage") do |p|
      p["thread_ts"] == thread && p["text"] == "Which service should I check?"
    end
    expect(question["params"]["channel"]).to eq(channel)
    wait_for_phase(workflow_id, "waiting_human")
    expect(wait_for_run(run_id, status: "waiting_human", timeout_ms: 30_000).status).to eq("waiting_human")
    forget_trigger_accepted(run_id)

    reply = { "type" => "message", "user" => "U_STARTER", "channel" => channel, "thread_ts" => thread,
              "ts" => "#{thread.split('.').first}.999999", "text" => "payments-api is the one" }
    expect(gateway.slack_event(envelope.merge("event_id" => "Ev#{SecureRandom.hex(6)}", "event" => reply)).status)
      .to eq(200)

    outcome = wait_for_workflow(workflow_id)
    expect(outcome["status"]).to eq("succeeded")
    expect(outcome["summary"]).to include("Checked payments-api")
    expect(audit_events(run_id).find { |e| e.kind == "slack.reply" }.detail).to include("delivered" => true)
    expect(fake_llm.requests.last.to_json).to include("payments-api is the one")
    expect(wait_for_run(run_id).status).to eq("succeeded")
    asked = Registry::ToolCall.where(run_id: run_id).map { |row| store.find_tool_call(row.idempotency_key) }
    expect(asked.map { |r| [r.turn, r.call.name, r.status, r.result_status] })
      .to eq([[1, "ask_human", "finished", "ok"]])
    final = fake_slack.wait_for("chat.postMessage") do |p|
      p["thread_ts"] == thread && p["text"].start_with?("Run succeeded")
    end
    expect(final["params"]["channel"]).to eq(channel)
  end

  it "posts each of the agent's post_message calls as its own message in the run's thread" do
    fake_llm.load("slack_posts")
    channel, thread, run_id = mention("report on the service")
    expect(wait_for_run(run_id).status).to eq("succeeded")

    posts = fake_slack.calls("chat.postMessage").map { |c| c["params"] }
                      .select { |p| p["thread_ts"] == thread && p["text"].start_with?("e2e post") }
    expect(posts.map { |p| [p["channel"], p["text"]] })
      .to eq([[channel, "e2e post one: looking at the service"], [channel, "e2e post two: the service is fine"]])
    expect(fake_slack.calls("chat.update").map { |c| c["params"]["channel"] }).not_to include(channel)
    notified = audit_events(run_id).select { |e| e.kind == "notify.message" && e.detail["kind"] == "message" }
    expect(notified.map { |e| [e.detail["text"], e.detail["sink"]] })
      .to eq([["e2e post one: looking at the service", "slack"], ["e2e post two: the service is fine", "slack"]])
  end

  it "names the write binding an approved call would lease, opens View details, and goes on after a Deny" do
    fake_llm.load("slack_credential")
    reply = gateway.start_run("e2e", "e2e-slack", { "text" => "deploy" }, dedupe_key: SecureRandom.hex(8))
    expect(reply.status).to eq(202)
    run_id = reply.body.fetch("run_id")
    wait_for_phase(reply.body.fetch("workflow_id"), "waiting_approval")
    request = store.approvals_for_run(run_id).first.request
    expect([request.call.name, request.credential]).to eq(%w[notion__create_writeup slack-deploy-token])
    requested = audit_events(run_id).find { |e| e.kind == "approval.requested" }
    expect(requested.detail).to include("credential" => "slack-deploy-token", "sink" => "slack")

    posted = fake_slack.wait_for("chat.postMessage") { |p| p["blocks"].is_a?(Array) && p["text"].include?(run_id) }
    fields = posted["params"]["blocks"].find { |b| b["fields"] }["fields"].pluck("text")
    expect(fields).to include("*Credential*\n`slack-deploy-token`")
    message = posted.fetch("response").slice("channel", "ts")
    forget_trigger_accepted(run_id)

    # View details: a modal for whoever clicked, with the complete call and why it waits.
    expect(click("details:#{request.id}", message, user: "U_RANDOM", trigger_id: "777.1.view").status).to eq(200)
    opened = fake_slack.wait_for("views.open") { |p| p["trigger_id"] == "777.1.view" }
    view = opened["params"]["view"]
    expect([view["type"], view["private_metadata"], opened.dig("response", "ok")]).to eq(["modal", request.id, true])
    texts = view["blocks"].map { |b| b.dig("text", "text") || b["fields"]&.pluck("text") }.flatten.compact.join("\n")
    expect(texts).to include('"title": "e2e deploy"', '"reason": "ship the e2e build"',
                             "*Credential*\n`slack-deploy-token`", "*Risk*\n`write`",
                             "*Policy decision*\n`require_approval` (yaml)")
    expect(texts).not_to include("secret/fleet") # the credential by name only, never where it lives
    expect(run_row(run_id).status).to eq("waiting_approval")

    expect(click("deny:#{request.id}", message, user: "U_APPROVER").status).to eq(200)
    expect(wait_for_workflow(reply.body.fetch("workflow_id"))["status"]).to eq("succeeded")
    expect(store.find_approval(request.id).decision.to_h).to include("approved" => false, "approver" => "U_APPROVER")
    expect(transcript(run_id).select { |m| m.role == "tool" }.map(&:content).first)
      .to start_with("denied: approval denied by U_APPROVER")
    denied = store.find_tool_call(request.id)
    expect([denied.status, denied.credentials_used]).to eq(["denied", []]) # the gated credential was never leased
    update = fake_slack.wait_for("chat.update") { |p| p["ts"] == message["ts"] }
    expect(update["params"]["text"]).to eq("Denied by U_APPROVER: notion__create_writeup (#{request.id})")
  end
end
