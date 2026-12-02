# typed: strict
# frozen_string_literal: true

require "json"
require "logger"
require "time"
require "sorbet-runtime"
require "fleet/contracts"
require "fleet/registry"
require "fleet/control/slack/blocks"
require "fleet/control/slack/client"
require "fleet/control/slack/threads"

module Fleet
  module Control
    # Outbound human-facing messages (design §14): a logger sink for local runs and the
    # Slack sink for deployments. Every delivery is also an audit event, written by the
    # activity that calls the notifier.
    class Notifier
      extend T::Sig

      # `kind`: `message` (the agent's post_message: always a new message), `progress` (a
      # status line edited in place), `question` (ask_human), `approval` (Block Kit buttons),
      # `final`.
      class Message < T::Struct
        include Contracts::Serializable
        extend T::Sig

        const :run_id, String
        const :channel, T.nilable(String), default: nil # "#name" from the plan's output channel
        const :text, String
        const :kind, String, default: "message"
        const :conversation, T.nilable(Contracts::Conversation), default: nil # the trigger's thread
        const :approval, T.nilable(Contracts::ApprovalRequest), default: nil # kind == "approval"
        const :idempotency_key, T.nilable(String), default: nil # one post per key across retries

        # The approval message for `request`, however it was raised (the workflow's
        # approval.request activity, or the gateway's OpenAPPA authority): posted once per
        # request id, with the exact call, the credential, and how to decide it.
        sig { params(request: Contracts::ApprovalRequest).returns(Message) }
        def self.approval(request)
          approvers = request.approvers.empty? ? "any approver" : request.approvers.join(", ")
          cred = request.credential ? " using credential #{request.credential}" : ""
          text = "Approval #{request.id} requested for run #{request.run_id} (turn #{request.turn}): " \
                 "#{request.call.name}(#{JSON.generate(request.call.arguments)})#{cred}. " \
                 "Reason: #{request.reason}. Approvers: #{approvers}. Expires #{request.expires_at}. " \
                 "Decide with `fleet approve #{request.id}` or `fleet deny #{request.id}`."
          new(run_id: request.run_id, channel: request.channel, kind: "approval", text: text, approval: request,
              idempotency_key: "#{request.run_id}:approval:#{request.id}")
        end
      end

      class Sink
        extend T::Sig
        extend T::Helpers

        abstract!

        sig { abstract.returns(String) }
        def name; end

        sig { abstract.params(message: Message).void }
        def deliver(message); end

        # The sink that actually delivers `message`; its name goes into the audit trail.
        sig { params(_message: Message).returns(Sink) }
        def route(_message)
          self
        end
      end

      # Writes each message to a Logger (stdout by default). Used by `fleet run --local` and
      # by deployments until Slack is wired.
      class LoggerSink < Sink
        extend T::Sig

        sig { params(logger: T.nilable(Logger)).void }
        def initialize(logger: nil)
          super()
          @logger = T.let(logger || Logger.new($stdout), Logger)
        end

        sig { override.returns(String) }
        def name
          "logger"
        end

        sig { override.params(message: Message).void }
        def deliver(message)
          target = message.channel ? " -> #{message.channel}" : ""
          @logger.info("[#{message.run_id}] #{message.kind}#{target}: #{message.text}")
        end
      end

      # Slack transport (design §14): messages go into the run's thread, which is the
      # trigger's conversation, the thread recorded for the run, or a fresh thread under the
      # first message posted to the plan's output channel. `progress` edits one message in
      # place; `approval` posts Block Kit with Approve, Deny and View details; everything
      # else, the agent's own post_message calls included, is a new thread reply. The message
      # ids it needs across activity attempts and worker replicas live in the registry
      # (Slack::Threads), never in the process; a message with an idempotency key is posted
      # once however often the activity is retried. A run with no Slack destination at all (no
      # Slack trigger, no output channel) goes to the fallback sink, so turning Slack on never
      # breaks notifications for agents that do not use it.
      class SlackSink < Sink
        extend T::Sig

        class Error < StandardError; end

        sig do
          params(client: Slack::Client, store: Registry::Store, fallback: T.nilable(Sink),
                 clock: T.proc.returns(Time)).void
        end
        def initialize(client:, store:, fallback: nil, clock: -> { Time.now.utc })
          super()
          @client = client
          @store = store
          @fallback = T.let(fallback || LoggerSink.new, Sink)
          @clock = clock
        end

        sig { override.returns(String) }
        def name
          "slack"
        end

        sig { override.params(message: Message).returns(Sink) }
        def route(message)
          destination(message).nil? ? @fallback : self
        end

        sig { override.params(message: Message).void }
        def deliver(message)
          return @fallback.deliver(message) if destination(message).nil?

          case message.kind
          when "approval" then deliver_approval(message)
          when "progress" then deliver_progress(message)
          else post(message, message.text)
          end
        end

        private

        sig { params(message: Message).void }
        def deliver_progress(message)
          existing = Slack::Threads.progress_for(@store, message.run_id)
          if existing
            @client.update_message(channel: existing.fetch("channel"), message_ts: existing.fetch("ts"),
                                   text: message.text)
          else
            posted = post(message, message.text)
            Slack::Threads.record_progress(@store, run_id: message.run_id, posted: posted, now: now)
          end
        end

        sig { params(message: Message).void }
        def deliver_approval(message)
          request = message.approval or raise Error, "approval message for #{message.run_id} carries no request"
          post(message, Slack::Blocks.approval_text(request), blocks: Slack::Blocks.approval(request))
        end

        # Posts into the run's thread; a post to a bare channel becomes the run's thread.
        sig do
          params(message: Message, text: String, blocks: T.nilable(T::Array[Slack::Blocks::Block]))
            .returns(T::Hash[String, String])
        end
        def post(message, text, blocks: nil)
          key = message.idempotency_key
          already = key && Slack::Threads.posted_for(@store, message.run_id, key)
          return already if already

          channel, thread = T.must(destination(message))
          posted = @client.post_message(channel: channel, text: text, thread_ts: thread, blocks: blocks)
          Slack::Threads.record_posted(@store, run_id: message.run_id, key: key, posted: posted, now: now) if key
          if thread.nil?
            root = Contracts::Conversation.new(type: "slack_thread", channel: posted.fetch("channel"),
                                               thread: posted.fetch("ts"))
            Slack::Threads.record_thread(@store, run_id: message.run_id, conversation: root, caller: nil, now: now)
          end
          posted
        end

        # [channel, thread ts]: the trigger's thread, else the run's recorded thread, else the
        # bare output channel; nil when the run has none of them.
        sig { params(message: Message).returns(T.nilable([String, T.nilable(String)])) }
        def destination(message)
          thread = slack_thread(message.conversation) || slack_thread(Slack::Threads.thread_for(@store, message.run_id))
          return thread if thread

          channel = message.channel
          channel.nil? ? nil : [channel, nil]
        end

        sig { params(conversation: T.nilable(Contracts::Conversation)).returns(T.nilable([String, T.nilable(String)])) }
        def slack_thread(conversation)
          return nil if conversation.nil? || conversation.type != "slack_thread"

          channel = conversation.channel
          channel.nil? ? nil : [channel, conversation.thread]
        end

        sig { returns(String) }
        def now
          @clock.call.iso8601
        end
      end

      sig { returns(Sink) }
      attr_reader :sink

      sig { params(sink: T.nilable(Sink)).void }
      def initialize(sink: nil)
        @sink = T.let(sink || LoggerSink.new, Sink)
      end

      # Delivers through the configured sink (or its fallback) and returns the name of the
      # sink that delivered, for the audit trail.
      sig { params(message: Message).returns(String) }
      def deliver(message)
        target = @sink.route(message)
        target.deliver(message)
        target.name
      end
    end
  end
end
