# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/contracts"
require "fleet/control/slack/threads"
require "fleet/gateway/http_error"
require "fleet/gateway/slack/app"
require "fleet/gateway/slack/receipts"

module Fleet
  module Gateway
    module Slack
      # Events API deliveries (design §7.1, §14): an `app_mention` starts a run for the agent
      # the trigger word names; a `message` in a run's thread becomes a `human_message`
      # signal when its author may talk to the run. Every delivery is claimed by its Slack
      # event id first, so retries and replicas never act twice.
      class Events
        extend T::Sig

        Payload = T.type_alias { T::Hash[String, T.untyped] }

        sig { params(app: App).void }
        def initialize(app:)
          @app = app
        end

        # Handles one `event_callback` envelope. Always answers 200 so Slack stops retrying;
        # user-facing problems go back as ephemeral notes.
        sig { params(envelope: Payload).returns(Outcome) }
        def handle(envelope)
          event = envelope["event"]
          event_id = envelope["event_id"]
          if event.is_a?(Hash) && event_id.is_a?(String)
            case event["type"]
            when "app_mention" then mention(event_id, event)
            when "message" then reply(event_id, event, bot_user_id(envelope))
            end
          end
          Outcome.new(status: 200, body: {})
        end

        private

        sig { params(event_id: String, event: Payload).void }
        def mention(event_id, event)
          user, channel = event.values_at("user", "channel").map(&:to_s)
          thread = (event["thread_ts"] || event["ts"]).to_s
          match = @app.router.mention(event["text"].to_s, channel)
          conversation = Contracts::Conversation.new(type: "slack_thread", channel: channel, thread: thread)
          agent = Contracts::AgentRef.new(team: match.version.team, name: match.version.name)
          return unless @app.claim(event_id: event_id, agent: agent, user_id: user, reason: "mention received")

          outcome = @app.start_run(trigger_id: Receipts.trigger_id(event_id), version: match.version, user_id: user,
                                   conversation: conversation, payload: { "text" => match.text, "event" => event })
          announce(outcome, agent, channel, user, thread)
        rescue Router::Rejection, HttpError => e
          @app.ephemeral(channel, user, e.message, thread: thread)
        end

        sig do
          params(outcome: Outcome, agent: Contracts::AgentRef, channel: String, user: String, thread: String).void
        end
        def announce(outcome, agent, channel, user, thread)
          if outcome.status >= 400
            @app.ephemeral(channel, user, "Could not start `#{agent}`: #{outcome.error_message}", thread: thread)
          else
            @app.post(channel, "Run `#{outcome.body['run_id']}` started for `#{agent}`.", thread: thread)
          end
        end

        # A human reply in a thread that belongs to an active run.
        sig { params(event_id: String, event: Payload, bot: T.nilable(String)).void }
        def reply(event_id, event, bot)
          return unless human_thread_reply?(event, bot)

          user, channel, thread, text = event.values_at("user", "channel", "thread_ts", "text").map(&:to_s)
          run = Control::Slack::Threads.find_run(@app.store, channel: channel, thread: thread)
          return if run.nil?
          return refuse(run, channel, user, thread) unless @app.access.may_control?(user, run)
          return unless @app.claim(event_id: event_id, agent: run.agent, user_id: user, reason: "human_message",
                                   run_id: run.run_id, payload: { "text" => text, "event" => event })

          message = Contracts::HumanMessage.new(from: user, text: text, at: @app.now)
          delivered = @app.signal(run.run_id, "human_message", message.to_h)
          @app.audit(run.run_id, "slack.reply", user, { "event_id" => event_id, "delivered" => delivered })
          return if delivered

          @app.ephemeral(channel, user, "Run `#{run.run_id}` is no longer running.", thread: thread)
        end

        sig { params(run: Registry::RunRecord, channel: String, user: String, thread: String).void }
        def refuse(run, channel, user, thread)
          allowed = @app.access.allowed_description(run)
          @app.ephemeral(channel, user, "Only #{allowed} can reply to run `#{run.run_id}`; your message was not " \
                                        "passed to the agent.", thread: thread)
        end

        # Threaded, from a person, not a mention (those arrive as `app_mention` too).
        sig { params(event: Payload, bot: T.nilable(String)).returns(T::Boolean) }
        def human_thread_reply?(event, bot)
          thread = event["thread_ts"]
          return false if !thread.is_a?(String) || thread == event["ts"] || event["subtype"] || event["bot_id"]
          return false if event["user"].to_s.empty? || event["user"] == bot

          !(bot && event["text"].to_s.include?("<@#{bot}>"))
        end

        sig { params(envelope: Payload).returns(T.nilable(String)) }
        def bot_user_id(envelope)
          authorization = Array(envelope["authorizations"]).first
          id = authorization.is_a?(Hash) ? authorization["user_id"] : nil
          id.is_a?(String) ? id : nil
        end
      end
    end
  end
end
