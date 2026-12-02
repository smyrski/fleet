# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/contracts"
require "fleet/registry"
require "fleet/control/slack/threads"
require "fleet/gateway/http_error"
require "fleet/gateway/ids"
require "fleet/gateway/slack/app"

module Fleet
  module Gateway
    module Slack
      # The `/fleet` slash command (design §14): `run <team>/<agent> <text>` opens a thread in
      # the channel and starts a run with it (for agents that declare a `slack` trigger),
      # `cancel <run_id>` signals a graceful stop,
      # `status <run_id>` reads the registry. Every answer is an ephemeral response body.
      class Commands
        extend T::Sig

        Payload = T.type_alias { T::Hash[String, T.untyped] }

        USAGE = "Usage: `/fleet run <team>/<agent> <text>`, `/fleet cancel <run_id>`, `/fleet status <run_id>`."

        sig { params(app: App).void }
        def initialize(app:)
          @app = app
        end

        # `params` is the slash command form: text, user_id, channel_id, trigger_id.
        sig { params(params: Payload).returns(Outcome) }
        def handle(params)
          words = params["text"].to_s.split(/\s+/)
          user = params["user_id"].to_s
          text = case words.shift
                 when "run" then run(params, user, words.shift.to_s, words.join(" "))
                 when "cancel" then cancel(user, words.shift.to_s)
                 when "status" then status(words.shift.to_s)
                 else USAGE
                 end
          Outcome.new(status: 200, body: { "response_type" => "ephemeral", "text" => text })
        end

        private

        sig { params(params: Payload, user: String, target: String, text: String).returns(String) }
        def run(params, user, target, text)
          team, name = target.split("/", 2)
          return USAGE if team.nil? || team.empty? || name.nil? || name.empty?

          agent = Contracts::AgentRef.new(team: team, name: name)
          version = @app.store.find_agent_version(agent)
          return "Unknown agent `#{agent}`." if version.nil?
          return "`#{agent}` has no Slack trigger." unless version.triggers.any? { |t| t["type"] == "slack" }

          start(params, user, version, agent, text)
        rescue HttpError => e
          "Could not start `#{target}`: #{e.message}"
        end

        # Opens the thread with a root message, then starts the run in it.
        sig do
          params(params: Payload, user: String, version: Registry::AgentVersionRecord, agent: Contracts::AgentRef,
                 text: String).returns(String)
        end
        def start(params, user, version, agent, text)
          root = @app.post(params["channel_id"].to_s, "<@#{user}> started `#{agent}`: #{text}")
          return "Could not post to this channel; invite the bot first." if root.nil?

          conversation = Contracts::Conversation.new(type: "slack_thread", channel: root.fetch("channel"),
                                                     thread: root.fetch("ts"))
          command = params.slice("command", "text", "channel_name")
          outcome = @app.start_run(trigger_id: trigger_id(params), version: version, user_id: user,
                                   conversation: conversation, payload: { "text" => text, "command" => command })
          return "Could not start `#{agent}`: #{outcome.error_message}" if outcome.status >= 400

          "Started run `#{outcome.body['run_id']}` for `#{agent}`; follow it in the thread."
        end

        sig { params(user: String, run_id: String).returns(String) }
        def cancel(user, run_id)
          run = @app.store.get_run(run_id)
          return "Unknown run `#{run_id}`." if run.nil?
          unless @app.access.may_control?(user, run)
            return "Only #{@app.access.allowed_description(run)} can cancel `#{run_id}`."
          end

          delivered = @app.signal(run_id, "cancel", {})
          @app.audit(run_id, "slack.cancel", user, { "delivered" => delivered })
          delivered ? "Cancel requested for `#{run_id}`." : "Run `#{run_id}` is not running."
        end

        sig { params(run_id: String).returns(String) }
        def status(run_id)
          run = @app.store.get_run(run_id)
          return "Unknown run `#{run_id}`." if run.nil?

          finished = run.finished_at
          spend = Money.format_usd(run.spend_usd_micros, places: 4)
          lines = ["`#{run.run_id}` (`#{run.agent}`): *#{run.status}*",
                   "turns #{run.turns}, tool calls #{run.tool_calls}, spend #{spend}",
                   finished ? "started #{run.started_at}, finished #{finished}" : "started #{run.started_at}"]
          summary = run.outcome&.summary
          lines << "summary: #{summary}" if summary && !summary.empty?
          lines.join("\n")
        end

        # Slash commands carry no event id; the trigger id is unique per invocation.
        sig { params(params: Payload).returns(String) }
        def trigger_id(params)
          id = params["trigger_id"].to_s
          id.empty? ? Ids.event_id : "slack:cmd:#{id}"
        end
      end
    end
  end
end
