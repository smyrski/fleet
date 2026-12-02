# typed: false
# frozen_string_literal: true

require "support/slack_requests"

RSpec.describe "POST /slack/events", type: :request do
  include_context "with the Slack app"

  let(:channel) { "C0123" }
  let(:root_ts) { "1730000000.000100" }

  define_method(:envelope) do |event, event_id: "Ev1", bot: "UBOT"|
    { "type" => "event_callback", "event_id" => event_id, "authorizations" => [{ "user_id" => bot }],
      "event" => event }
  end

  define_method(:mention) do |text: "<@UBOT> triage payments api is down", user: "U0STARTER", event_id: "Ev1"|
    envelope({ "type" => "app_mention", "user" => user, "channel" => channel, "ts" => root_ts, "text" => text },
             event_id: event_id)
  end

  define_method(:reply) do |text: "it is the api pod", user: "U0STARTER", event_id: "Ev2", **extra|
    envelope({ "type" => "message", "user" => user, "channel" => channel, "thread_ts" => root_ts, "ts" => "1730.2",
               "text" => text }.merge(extra), event_id: event_id)
  end

  # A run started from a mention in the thread, its workflow past `pending`; returns its
  # run id.
  define_method(:start_from_mention) do
    register_slack_agent
    stub_start
    post_slack_json "/slack/events", mention
    expect(response).to have_http_status(:ok)
    store.update_run(started[:run_id], { status: "running" })
    started[:run_id]
  end

  describe "request verification" do
    it "answers the url_verification handshake when signed" do
      post_slack_json "/slack/events", { "type" => "url_verification", "challenge" => "abc" }
      expect(response).to have_http_status(:ok)
      expect(json).to eq("challenge" => "abc")
    end

    it "refuses bad signatures, other secrets, and stale timestamps" do
      body = { "type" => "url_verification", "challenge" => "abc" }
      post_slack_json "/slack/events", body, secret: "wrong"
      expect(response).to have_http_status(:unauthorized)
      expect(json).to eq("error" => "invalid Slack signature")
      post_slack_json "/slack/events", body, timestamp: (Time.now.to_i - 301).to_s
      expect(response).to have_http_status(:unauthorized)
      post "/slack/events", params: JSON.generate(body), headers: { "CONTENT_TYPE" => "application/json" }
      expect(response).to have_http_status(:unauthorized)
    end

    it "is unavailable until Slack is configured" do
      Fleet::Gateway::Slack::Runtime.config = Fleet::Gateway::Slack::Config.new
      post_slack_json "/slack/events", {}
      expect(response).to have_http_status(:service_unavailable)
      expect(json).to eq("error" => "Slack is not configured")
    end

    it "refuses oversized bodies, rate-limited sources, and invalid JSON" do
      post_slack_json "/slack/events", "x" * ((1024 * 1024) + 1)
      expect(response).to have_http_status(:payload_too_large)

      post_slack_json "/slack/events", "{nope"
      expect(response).to have_http_status(:bad_request)
      expect(json).to eq("error" => "invalid JSON body")
      post_slack_json "/slack/events", "[]"
      expect(json).to eq("error" => "body must be a JSON object")

      Fleet::Gateway::Runtime.rate_limiter = Fleet::Gateway::RateLimiter.new(per_minute: 1)
      post_slack_json "/slack/events", ""
      expect(response).to have_http_status(:ok)
      post_slack_json "/slack/events", ""
      expect(response).to have_http_status(:too_many_requests)
    end

    it "acknowledges unknown envelopes and hides internal errors" do
      post_slack_json "/slack/events", { "type" => "app_rate_limited" }
      expect(response).to have_http_status(:ok)
      expect(response.headers["X-Slack-No-Retry"]).to eq("1")

      allow(Fleet::Gateway::Slack::Runtime).to receive(:events).and_raise(RuntimeError, "xoxb-leak")
      post_slack_json "/slack/events", envelope({})
      expect(response).to have_http_status(:internal_server_error)
      expect(json).to eq("error" => "internal error")
    end
  end

  describe "mentions" do
    it "starts a run whose conversation is the mention's thread and announces it there" do
      run_id = start_from_mention
      expect(client).to have_received(:start_workflow) do |_type, input, **options|
        expect(options[:id]).to eq("agent:payments/k8s-alert-triage:slack:Ev1")
        expect(input["trigger"]["conversation"]).to eq("type" => "slack_thread", "channel" => channel,
                                                       "thread" => root_ts)
        expect(input["trigger"]["caller"]).to eq("type" => "user", "id" => "U0STARTER")
        expect(input["trigger"]["payload"]["text"]).to eq("payments api is down")
        expect(input["trigger"]["labels"]).to eq("channel" => channel)
      end
      threads = Fleet::Control::Slack::Threads
      expect(threads.thread_for(store, run_id).to_h).to include("channel" => channel, "thread" => root_ts)
      expect(threads.caller_for(store, run_id)).to eq("U0STARTER")
      expect(slack_posts).to eq([{ channel: channel, text: "Run `#{run_id}` started for `payments/k8s-alert-triage`.",
                                   thread_ts: root_ts }])
      expect(store.trigger_events.map { |t| t.event.id }).to eq(["slack:Ev1"])
    end

    it "acts once on a retried or duplicated delivery" do
      start_from_mention
      post_slack_json "/slack/events", mention
      expect(response).to have_http_status(:ok)
      expect(client).to have_received(:start_workflow).once
      expect(slack_posts.size).to eq(1)
    end

    it "tells the user when the mention routes nowhere" do
      register_slack_agent
      post_slack_json "/slack/events", mention(text: "<@UBOT>")
      post_slack_json "/slack/events", mention(text: "<@UBOT> deploy now", event_id: "Ev3")
      allow(slack).to receive(:channel_name).and_return("#random")
      post_slack_json "/slack/events", mention(event_id: "Ev4")
      expect(ephemerals.pluck(:text)).to eq(
        ["Tell me what to do: `@fleet <trigger-word> <text>`.", "Unknown trigger word `deploy`. Available: `triage`.",
         "`triage` is not enabled in this channel."]
      )
      expect(ephemerals.map { |e| [e[:user], e[:thread_ts]] }.uniq).to eq([["U0STARTER", root_ts]])
    end

    it "applies the slack trigger's own max_parallel" do
      register_slack_agent(triggers: [{ "type" => "slack", "mention" => "triage", "channels" => ["#payments-oncall"],
                                        "concurrency" => { "max_parallel" => 1 } }])
      store.create_run(Factories.run_record(run_id: "run_busy"))
      post_slack_json "/slack/events", mention
      expect(ephemerals.last[:text]).to start_with("Could not start `payments/k8s-alert-triage`: max_parallel (1)")
    end

    it "reports start failures privately" do
      register_slack_agent
      2.times { |i| store.create_run(Factories.run_record(run_id: "run_busy#{i}")) }
      post_slack_json "/slack/events", mention
      expect(ephemerals.last[:text]).to start_with("Could not start `payments/k8s-alert-triage`: max_parallel (2)")

      store.update_run("run_busy0", { status: "succeeded" })
      allow(client).to receive(:start_workflow).and_raise(RuntimeError, "temporal down")
      post_slack_json "/slack/events", mention(event_id: "Ev5")
      expect(ephemerals.last[:text]).to eq("failed to start workflow")
    end
  end

  describe "thread replies (ask_human)" do
    it "signals human_message to the run's workflow for the run's starter" do
      run_id = start_from_mention
      stub_signal
      post_slack_json "/slack/events", reply
      expect(response).to have_http_status(:ok)
      expect(client).to have_received(:workflow_handle).with("agent:payments/k8s-alert-triage:slack:Ev1")
      expect(handle).to have_received(:signal).with("human_message", hash_including("from" => "U0STARTER",
                                                                                    "text" => "it is the api pod"))
      audit = store.audit_for_run(run_id).find { |e| e.kind == "slack.reply" }
      expect(audit.detail).to eq("event_id" => "Ev2", "delivered" => true)
      expect(audit.actor).to eq("user:U0STARTER")
      expect(store.trigger_events.find { |t| t.event.id == "slack:Ev2" }.run_id).to eq(run_id)
    end

    it "finds the run's workflow from its row, with no trigger_accepted audit event" do
      run_id = start_from_mention
      Registry::AuditEvent.where(run_id: run_id, kind: "trigger_accepted").delete_all
      stub_signal
      post_slack_json "/slack/events", reply
      expect(client).to have_received(:workflow_handle).with(store.get_run(run_id).workflow_id)
      expect(handle).to have_received(:signal).once
    end

    it "does not route a reply to a run still pending, which may have lost the Temporal start race" do
      run_id = start_from_mention
      store.update_run(run_id, { status: "pending" })
      stub_signal
      post_slack_json "/slack/events", reply
      expect(handle).not_to have_received(:signal)
      expect(store.audit_for_run(run_id).map(&:kind)).not_to include("slack.reply")
    end

    it "accepts replies from the plan's approver group and drops duplicates" do
      start_from_mention
      stub_signal
      post_slack_json "/slack/events", reply(user: "U0ONCALL")
      post_slack_json "/slack/events", reply(user: "U0ONCALL")
      expect(handle).to have_received(:signal).once
    end

    it "ignores and explains replies from users who may not talk to the run" do
      run_id = start_from_mention
      stub_signal
      post_slack_json "/slack/events", reply(user: "U0STRANGER")
      expect(handle).not_to have_received(:signal)
      expect(ephemerals.last).to include(user: "U0STRANGER", thread_ts: root_ts)
      expect(ephemerals.last[:text]).to eq("Only <@U0STARTER>, @payments-oncall can reply to run `#{run_id}`; " \
                                           "your message was not passed to the agent.")
    end

    it "tells the user when the run's workflow is gone" do
      run_id = start_from_mention
      stub_signal(delivered: false)
      post_slack_json "/slack/events", reply
      expect(ephemerals.last[:text]).to eq("Run `#{run_id}` is no longer running.")
    end

    it "ignores bot posts, edits, top-level messages, mentions of the bot, and threads without a run" do
      start_from_mention
      stub_signal
      [reply(bot_id: "B1"), reply(subtype: "message_changed"), reply(user: ""), reply(user: "UBOT"),
       reply(text: "<@UBOT> triage again"), reply(thread_ts: nil), reply(thread_ts: "1730.2"),
       reply(thread_ts: "9999.1")].each_with_index do |body, i|
        body["event_id"] = "Ev#{10 + i}"
        post_slack_json "/slack/events", body
        expect(response).to have_http_status(:ok)
      end
      post_slack_json "/slack/events", { "type" => "event_callback", "event_id" => "Ev30" }
      post_slack_json "/slack/events", envelope({ "type" => "reaction_added" }, event_id: "Ev31")
      post_slack_json "/slack/events", reply.merge("event_id" => nil)
      expect(handle).not_to have_received(:signal)
      expect(ephemerals).to eq([])
    end

    it "works without knowing the bot's own user id" do
      start_from_mention
      stub_signal
      [{ "authorizations" => nil }, { "authorizations" => ["x"] }, { "authorizations" => [{ "user_id" => 1 }] }]
        .each_with_index do |auth, i|
        post_slack_json "/slack/events", reply(event_id: "Ev#{40 + i}").merge(auth)
      end
      expect(handle).to have_received(:signal).exactly(3).times
    end
  end
end
