# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/contracts"
require "fleet/registry"
require "fleet/control/slack/client"
require "fleet/control/slack/threads"
require "fleet/gateway/authority"
require "fleet/gateway/http_error"
require "fleet/gateway/ids"
require "fleet/gateway/ingress"
require "fleet/gateway/launcher"
require "fleet/gateway/run_workflow"
require "fleet/gateway/slack/access"
require "fleet/gateway/slack/receipts"
require "fleet/gateway/slack/router"

module Fleet
  module Gateway
    module Slack
      # The collaborators every Slack handler shares, plus the operations they have in
      # common: starting a run for a Slack user (design §14), signaling a run's workflow,
      # ephemeral notes, and audit events. Responses to Slack are built by the handlers;
      # everything here either succeeds, raises `HttpError`, or logs and carries on when the
      # failure is only cosmetic (an ack that could not be posted).
      class App
        extend T::Sig

        SOURCE = "slack"
        Payload = T.type_alias { T::Hash[String, T.untyped] }

        sig { returns(Registry::Store) }
        attr_reader :store

        sig { returns(Ingress) }
        attr_reader :ingress

        sig { returns(Launcher) }
        attr_reader :launcher

        sig { returns(Control::Slack::Client) }
        attr_reader :client

        sig { returns(Access) }
        attr_reader :access

        sig { returns(Router) }
        attr_reader :router

        # Records decisions on the approvals the OpenAPPA authority opened (no workflow owns
        # them).
        sig { returns(Authority) }
        attr_reader :authority

        sig { returns(Log) }
        attr_reader :logger

        sig do
          params(store: Registry::Store, ingress: Ingress, launcher: Launcher, client: Control::Slack::Client,
                 access: Access, router: Router, authority: Authority, logger: Log, clock: Ids::Clock).void
        end
        def initialize(store:, ingress:, launcher:, client:, access:, router:, authority:, logger:, # rubocop:disable Metrics/ParameterLists
                       clock: Ids::CLOCK)
          @store = store
          @ingress = ingress
          @launcher = launcher
          @client = client
          @access = access
          @router = router
          @authority = authority
          @logger = logger
          @clock = clock
        end

        sig { returns(String) }
        def now
          @clock.call
        end

        # Starts a run through the ingress for a Slack user; the thread becomes the run's
        # conversation and is recorded for later replies. `payload` carries the user's `text`.
        # Returns the ingress outcome.
        sig do
          params(trigger_id: String, version: Registry::AgentVersionRecord, user_id: String,
                 conversation: Contracts::Conversation, payload: Payload).returns(Outcome)
        end
        def start_run(trigger_id:, version:, user_id:, conversation:, payload:)
          event = Contracts::TriggerEvent.new(
            id: trigger_id, source: SOURCE, received_at: now,
            agent: Contracts::AgentRef.new(team: version.team, name: version.name), dedupe_key: trigger_id,
            caller: Contracts::Caller.new(type: "user", id: user_id), conversation: conversation,
            payload: payload, labels: { "channel" => conversation.channel.to_s }
          )
          outcome = @ingress.accept(event)
          run_id = outcome.body["run_id"]
          if run_id.is_a?(String)
            Control::Slack::Threads.record_thread(@store, run_id: run_id, conversation: conversation, caller: user_id,
                                                          now: now)
          end
          outcome
        end

        # Signals the run's workflow; false when the run's row shows no workflow of its own at
        # work (none recorded, another namespace, still pending, or finished: RunWorkflow) or
        # the workflow already ended.
        sig { params(run_id: String, name: String, payload: T.untyped).returns(T::Boolean) }
        def signal(run_id, name, payload)
          run = @store.get_run(run_id)
          return false if run.nil? || RunWorkflow.refusal(run, namespace: @launcher.namespace, started: true)

          @launcher.signal(T.must(run.workflow_id), name, payload)
        end

        # Claims a Slack delivery for this replica; false when another one already has it.
        sig do
          params(event_id: String, agent: Contracts::AgentRef, user_id: String, reason: String,
                 run_id: T.nilable(String), payload: Payload).returns(T::Boolean)
        end
        def claim(event_id:, agent:, user_id:, reason:, run_id: nil, payload: {}) # rubocop:disable Metrics/ParameterLists
          trigger_id = Receipts.trigger_id(event_id)
          event = Contracts::TriggerEvent.new(id: trigger_id, source: SOURCE, received_at: now, agent: agent,
                                              dedupe_key: trigger_id,
                                              caller: Contracts::Caller.new(type: "user", id: user_id),
                                              payload: payload)
          claimed = Receipts.claim(Registry::TriggerEventRecord.new(event: event, accepted: !run_id.nil?,
                                                                    run_id: run_id, reason: reason))
          @logger.info("slack duplicate delivery dropped event_id=#{event_id}") unless claimed
          claimed
        end

        # A note only `user_id` sees. Never fatal: the Temporal work already happened.
        sig { params(channel: String, user_id: String, text: String, thread: T.nilable(String)).void }
        def ephemeral(channel, user_id, text, thread: nil)
          @client.post_ephemeral(channel: channel, user: user_id, text: text, thread_ts: thread)
        rescue Control::Slack::Client::Error => e
          @logger.warn("slack ephemeral failed channel=#{channel} error=#{e.message}")
        end

        sig { params(channel: String, text: String, thread: T.nilable(String)).returns(T.nilable(Payload)) }
        def post(channel, text, thread: nil)
          @client.post_message(channel: channel, text: text, thread_ts: thread)
        rescue Control::Slack::Client::Error => e
          @logger.warn("slack post failed channel=#{channel} error=#{e.message}")
          nil
        end

        sig { params(run_id: String, kind: String, user_id: String, detail: Payload).void }
        def audit(run_id, kind, user_id, detail)
          @store.record_audit(Registry::AuditEvent.new(run_id: run_id, kind: kind, actor: "user:#{user_id}",
                                                       detail: detail, created_at: now))
        end
      end
    end
  end
end
