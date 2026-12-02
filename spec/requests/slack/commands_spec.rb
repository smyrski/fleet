# typed: false
# frozen_string_literal: true

require "support/slack_requests"

RSpec.describe "POST /slack/commands", type: :request do
  include_context "with the Slack app"

  define_method(:command) do |text, user: "U0STARTER", trigger_id: "tr1"|
    post_slack_form "/slack/commands", { "command" => "/fleet", "text" => text, "user_id" => user,
                                         "channel_id" => "C0123", "channel_name" => "payments-oncall",
                                         "trigger_id" => trigger_id }
    expect(response).to have_http_status(:ok)
    expect(json["response_type"]).to eq("ephemeral")
    json["text"]
  end

  # A run started from the slash command; returns its run id.
  # A run started from the command whose workflow took it past `pending`.
  define_method(:run_from_command) do
    register_slack_agent
    stub_start
    command("run payments/k8s-alert-triage check the api")
    store.update_run(started[:run_id], { status: "running" })
    started[:run_id]
  end

  it "opens a thread with a root message and starts the run in it" do
    register_slack_agent
    stub_start
    text = command("run payments/k8s-alert-triage check the api")
    run_id = started[:run_id]
    expect(text).to eq("Started run `#{run_id}` for `payments/k8s-alert-triage`; follow it in the thread.")
    root = "<@U0STARTER> started `payments/k8s-alert-triage`: check the api"
    expect(slack_posts).to eq([{ channel: "C0123", text: root, thread_ts: nil }])
    expect(client).to have_received(:start_workflow) do |_type, input, **options|
      expect(options[:id]).to eq("agent:payments/k8s-alert-triage:slack:cmd:tr1")
      expect(input["trigger"]["conversation"]).to eq("type" => "slack_thread", "channel" => "C0123",
                                                     "thread" => "200.1")
      expect(input["trigger"]["payload"]).to include("text" => "check the api")
    end
    expect(Fleet::Control::Slack::Threads.caller_for(store, run_id)).to eq("U0STARTER")
  end

  it "generates a trigger id when Slack sends none" do
    register_slack_agent
    stub_start
    command("run payments/k8s-alert-triage go", trigger_id: "")
    expect(client).to have_received(:start_workflow).with(anything, anything, hash_including(id: /:evt_/))
  end

  it "explains usage, unknown agents, agents without a Slack trigger, and channels it cannot post to" do
    expect(command("")).to start_with("Usage:")
    expect(command("run payments")).to start_with("Usage:")
    expect(command("run /x")).to start_with("Usage:")
    expect(command("run payments/")).to start_with("Usage:")
    expect(command("run payments/nope hi")).to eq("Unknown agent `payments/nope`.")
    register_slack_agent(triggers: [{ "type" => "api" }])
    expect(command("run payments/k8s-alert-triage hi")).to eq("`payments/k8s-alert-triage` has no Slack trigger.")
    register_slack_agent
    allow(slack).to receive(:post_message).and_raise(Fleet::Control::Slack::Client::Error, "not_in_channel")
    expect(command("run payments/k8s-alert-triage hi")).to eq("Could not post to this channel; invite the bot first.")
  end

  it "reports start failures" do
    register_slack_agent
    2.times { |i| store.create_run(Factories.run_record(run_id: "run_busy#{i}")) }
    expect(command("run payments/k8s-alert-triage hi"))
      .to start_with("Could not start `payments/k8s-alert-triage`: max_")
    store.update_run("run_busy0", { status: "succeeded" })
    allow(client).to receive(:start_workflow).and_raise(RuntimeError, "down")
    expect(command("run payments/k8s-alert-triage hi", trigger_id: "tr2"))
      .to eq("Could not start `payments/k8s-alert-triage`: failed to start workflow")
  end

  it "reports a quota refusal with its reason" do
    register_slack_agent
    caps = Fleet::Gateway::TeamCaps.new(teams: { "payments" => Fleet::Gateway::TeamCap.new(daily_usd_micros: 1) })
    Fleet::Gateway::Runtime.config = Fleet::Gateway::Config.new(max_parallel: 2, team_caps: caps)
    expect(command("run payments/k8s-alert-triage hi")).to eq(
      "Could not start `payments/k8s-alert-triage`: quota_exceeded: team payments daily quota $0.000001 exceeded: " \
      "$0.000000 used, $5.000000 requested"
    )
  end

  it "cancels a run for its starter or an approver and refuses others" do
    run_id = run_from_command
    stub_signal
    expect(command("cancel #{run_id}", user: "U0STRANGER"))
      .to eq("Only <@U0STARTER>, @payments-oncall can cancel `#{run_id}`.")
    expect(command("cancel #{run_id}", user: "U0ONCALL")).to eq("Cancel requested for `#{run_id}`.")
    expect(handle).to have_received(:signal).with("cancel", {})
    expect(store.audit_for_run(run_id).find { |e| e.kind == "slack.cancel" }.actor).to eq("user:U0ONCALL")
    stub_signal(delivered: false)
    expect(command("cancel #{run_id}")).to eq("Run `#{run_id}` is not running.")
    expect(command("cancel run_nope")).to eq("Unknown run `run_nope`.")
  end

  it "does not signal a run whose row shows no workflow of its own at work" do
    run_id = run_from_command
    stub_signal
    # Still pending (it may have lost the Temporal start race), finished (its workflow id may
    # belong to a later run), or in another Temporal namespace.
    [{ status: "pending" }, { status: "succeeded" }, { status: "running", workflow_namespace: "other" }].each do |row|
      store.update_run(run_id, row)
      expect(command("cancel #{run_id}")).to eq("Run `#{run_id}` is not running.")
    end
    expect(handle).not_to have_received(:signal)
  end

  it "describes nobody when a run has no Slack starter and no approvers" do
    store.register_agent_version(
      Fleet::Registry::AgentVersionRecord.new(team: "payments", name: "k8s-alert-triage", bundle_hash: "sha256:abc",
                                              bundle_uri: "b.tar", plan: Factories.run_plan, created_at: "x")
    )
    store.create_run(Factories.run_record(run_id: "run_api"))
    store.create_run(Factories.run_record(run_id: "run_gone", bundle_hash: "sha256:old"))
    expect(command("cancel run_api")).to eq("Only nobody can cancel `run_api`.")
    expect(command("cancel run_gone")).to eq("Only nobody can cancel `run_gone`.")
  end

  it "shows a run's status" do
    store.create_run(Factories.run_record(run_id: "run_1", spend_usd_micros: 250_000, turns: 3))
    expect(command("status run_1")).to eq("`run_1` (`payments/k8s-alert-triage`): *running*\n" \
                                          "turns 3, tool calls 0, spend $0.2500\nstarted 2026-10-31T00:00:00Z")
    store.update_run("run_1", { status: "succeeded", finished_at: "2026-10-31T01:00:00Z",
                                outcome: Fleet::Contracts::RunOutcome.new(status: "succeeded", summary: "fixed").to_h })
    expect(command("status run_1")).to end_with("finished 2026-10-31T01:00:00Z\nsummary: fixed")
    store.update_run("run_1", { outcome: Fleet::Contracts::RunOutcome.new(status: "succeeded", summary: "").to_h })
    expect(command("status run_1")).not_to include("summary")
    expect(command("status run_x")).to eq("Unknown run `run_x`.")
  end
end
