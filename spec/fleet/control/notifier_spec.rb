# typed: false
# frozen_string_literal: true

require "stringio"
require "fleet/control/notifier"
require "support/slack_helpers"

RSpec.describe Fleet::Control::Notifier do
  let(:message) do
    Fleet::Control::Notifier::Message.new(run_id: "run_1", channel: "#ops", text: "hello", kind: "message")
  end

  describe described_class::LoggerSink do
    it "logs the message with its channel" do
      io = StringIO.new
      sink = described_class.new(logger: Logger.new(io))
      sink.deliver(message)
      expect(sink.name).to eq("logger")
      expect(io.string).to include("[run_1] message -> #ops: hello")
    end

    it "logs without a channel and defaults to stdout" do
      expect { described_class.new.deliver(Fleet::Control::Notifier::Message.new(run_id: "r", text: "t")) }
        .to output(/\[r\] message: t/).to_stdout
    end
  end

  describe described_class::SlackSink do
    subject(:sink) { described_class.new(client: client, store: store, clock: -> { Time.utc(2026, 10, 31, 1) }) }

    let(:client) { instance_double(Fleet::Control::Slack::Client) }
    let(:store) { Fleet::Registry::MemoryStore.new }
    let(:threads) { Fleet::Control::Slack::Threads }
    let(:posts) { [] }

    before do
      n = 0
      allow(client).to receive(:post_message) do |**args|
        posts << args
        { "channel" => "C0123", "ts" => "100.#{n += 1}" }
      end
      allow(client).to receive(:update_message)
    end

    define_method(:msg) do |**overrides|
      Fleet::Control::Notifier::Message.new(run_id: "run_1", text: "hello", **overrides)
    end

    it "posts into the trigger's thread and does not record a new one" do
      expect(sink.name).to eq("slack")
      sink.deliver(msg(kind: "question", conversation: SlackHelpers.thread, channel: "#ops"))
      expect(posts).to eq([{ channel: "C0123", text: "hello", thread_ts: "1730000000.000100", blocks: nil }])
      expect(threads.thread_for(store, "run_1")).to be_nil
    end

    it "opens a thread in the output channel with the first message and keeps the run in it" do
      sink.deliver(msg(channel: "#ops", conversation: Fleet::Contracts::Conversation.new(type: "none")))
      sink.deliver(msg(kind: "final", text: "done", channel: "#ops"))
      expect(posts.map { |p| [p[:channel], p[:thread_ts]] }).to eq([["#ops", nil], %w[C0123 100.1]])
      expect(threads.thread_for(store, "run_1").thread).to eq("100.1")
      expect(threads.caller_for(store, "run_1")).to be_nil
    end

    it "ignores a Slack conversation without a channel" do
      sink.deliver(msg(channel: "#ops", conversation: Fleet::Contracts::Conversation.new(type: "slack_thread")))
      expect(posts.first[:channel]).to eq("#ops")
    end

    it "hands a run with no Slack destination to the fallback sink" do
      io = StringIO.new
      fallback = Fleet::Control::Notifier::LoggerSink.new(logger: Logger.new(io))
      slack_sink = described_class.new(client: client, store: store, fallback: fallback)
      slack_sink.deliver(msg(kind: "final"))
      expect(posts).to eq([])
      expect(io.string).to include("[run_1] final: hello")
      expect { sink.deliver(msg) }.to output(/\[run_1\] message: hello/).to_stdout

      # The notifier audits the sink that delivered: the fallback until the run has a channel.
      expect(slack_sink.route(msg)).to be(fallback)
      expect(Fleet::Control::Notifier.new(sink: slack_sink).deliver(msg)).to eq("logger")
      expect(slack_sink.route(msg(channel: "#ops"))).to be(slack_sink)
      expect(Fleet::Control::Notifier.new(sink: slack_sink).deliver(msg(channel: "#ops"))).to eq("slack")
    end

    it "posts each of the agent's messages as a new thread reply, never over the last one" do
      sink.deliver(msg(text: "first", conversation: SlackHelpers.thread, idempotency_key: "run_1:notify:1:a"))
      sink.deliver(msg(text: "second", conversation: SlackHelpers.thread, idempotency_key: "run_1:notify:1:b"))
      expect(posts.map { |p| [p[:text], p[:thread_ts]] })
        .to eq([["first", "1730000000.000100"], ["second", "1730000000.000100"]])
      expect(client).not_to have_received(:update_message)
    end

    it "edits one progress message in place" do
      sink.deliver(msg(kind: "progress", text: "step 1", conversation: SlackHelpers.thread))
      sink.deliver(msg(kind: "progress", text: "step 2", conversation: SlackHelpers.thread))
      expect(posts.size).to eq(1)
      expect(client).to have_received(:update_message).with(channel: "C0123", message_ts: "100.1", text: "step 2")
    end

    it "posts approvals as Block Kit and refuses an approval without its request" do
      request = SlackHelpers.approval_request
      sink.deliver(msg(kind: "approval", approval: request, conversation: SlackHelpers.thread))
      expect(posts.first[:text]).to eq(Fleet::Control::Slack::Blocks.approval_text(request))
      expect(posts.first[:blocks]).to eq(Fleet::Control::Slack::Blocks.approval(request))
      expect { sink.deliver(msg(kind: "approval", channel: "#ops")) }
        .to raise_error(described_class::Error, /carries no request/)
    end

    it "posts once per idempotency key across retries" do
      2.times { sink.deliver(msg(conversation: SlackHelpers.thread, idempotency_key: "run_1:notify:1")) }
      expect(posts.size).to eq(1)
      expect(threads.posted_for(store, "run_1", "run_1:notify:1")).to eq("channel" => "C0123", "ts" => "100.1")
    end
  end

  it "delivers through the sink and returns its name" do
    sink = described_class::LoggerSink.new(logger: Logger.new(StringIO.new))
    expect(described_class.new(sink: sink).deliver(message)).to eq("logger")
  end

  it "builds the approval message for a request, keyed once per request" do
    request = SlackHelpers.approval_request
    approval = described_class::Message.approval(request)
    expect(approval.to_h).to include("run_id" => "run_1", "channel" => "#payments-oncall", "kind" => "approval",
                                     "idempotency_key" => "run_1:approval:apr_1", "approval" => request.to_h)
    expect(approval.text).to eq(
      "Approval apr_1 requested for run run_1 (turn 3): kubectl__rollout_undo({\"deploy\":\"api\"}) using " \
      "credential k8s-prod. Reason: roll back <the> deploy & retry. Approvers: U0APPROVER, @payments-oncall. " \
      "Expires 2026-10-31T02:00:00Z. Decide with `fleet approve apr_1` or `fleet deny apr_1`."
    )
    bare = described_class::Message.approval(SlackHelpers.approval_request(credential: nil, approvers: []))
    expect(bare.text).to include("kubectl__rollout_undo({\"deploy\":\"api\"}). Reason:", "Approvers: any approver.")
  end

  it "defaults to the logger sink" do
    expect(described_class.new.sink).to be_a(described_class::LoggerSink)
  end
end
