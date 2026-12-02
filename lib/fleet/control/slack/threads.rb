# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/contracts"
require "fleet/registry"

module Fleet
  module Control
    module Slack
      # The run <-> Slack thread mapping, kept in the registry's audit trail so every gateway
      # replica and control worker sees the same answer (design §8.8a). A run has at most one
      # `slack.thread` event (channel id, thread ts, the Slack user who started it); the
      # progress message a run edits in place is a `slack.progress` event, and every message
      # posted under an idempotency key is a `slack.posted` event so a retried activity does
      # not post twice.
      module Threads
        extend T::Sig

        THREAD_KIND = "slack.thread"
        PROGRESS_KIND = "slack.progress"
        POSTED_KIND = "slack.posted"
        ACTIVE_STATUSES = T.let(
          [Contracts::RunStatus::PENDING, Contracts::RunStatus::RUNNING, Contracts::RunStatus::WAITING_HUMAN,
           Contracts::RunStatus::WAITING_APPROVAL].freeze, T::Array[String]
        )

        # Records the thread a run talks in; true when this call recorded it. The registry
        # keeps one per run (Store#record_audit_once), so the gateway and the sink can both
        # try, even at once, without producing two mappings.
        sig do
          params(store: Registry::Store, run_id: String, conversation: Contracts::Conversation,
                 caller: T.nilable(String), now: String).returns(T::Boolean)
        end
        def self.record_thread(store, run_id:, conversation:, caller:, now:)
          detail = { "channel" => conversation.channel, "thread" => conversation.thread, "caller" => caller }
          store.record_audit_once(Registry::AuditEvent.new(run_id: run_id, kind: THREAD_KIND,
                                                           actor: caller ? "user:#{caller}" : "platform",
                                                           detail: detail, created_at: now))
        end

        sig { params(store: Registry::Store, run_id: String).returns(T.nilable(Contracts::Conversation)) }
        def self.thread_for(store, run_id)
          event = thread_event(store, run_id)
          return nil if event.nil?

          Contracts::Conversation.new(type: "slack_thread", channel: event.detail["channel"].to_s,
                                      thread: event.detail["thread"].to_s)
        end

        # The Slack user id that started the run from Slack, when there was one.
        sig { params(store: Registry::Store, run_id: String).returns(T.nilable(String)) }
        def self.caller_for(store, run_id)
          caller = thread_event(store, run_id)&.detail&.fetch("caller", nil)
          caller.is_a?(String) && !caller.empty? ? caller : nil
        end

        # The most recently started run whose thread is `channel`/`thread` and whose row shows
        # its own workflow at work: it names one and has left `pending`. A run that lost the
        # Temporal start race stays pending (with the winner's workflow id) until the gateway
        # cancels it, so it is never routed to.
        sig { params(store: Registry::Store, channel: String, thread: String).returns(T.nilable(Registry::RunRecord)) }
        def self.find_run(store, channel:, thread:)
          active_runs(store).find do |run|
            next false if run.workflow_id.nil? || run.status == Contracts::RunStatus::PENDING

            event = thread_event(store, run.run_id)
            event && event.detail["channel"] == channel && event.detail["thread"] == thread
          end
        end

        # `{"channel", "ts"}` of the run's in-place progress message, if one was posted.
        sig { params(store: Registry::Store, run_id: String).returns(T.nilable(T::Hash[String, String])) }
        def self.progress_for(store, run_id)
          event = store.audit_for_run(run_id).reverse.find { |e| e.kind == PROGRESS_KIND }
          return nil if event.nil?

          { "channel" => event.detail["channel"].to_s, "ts" => event.detail["ts"].to_s }
        end

        # `posted` is the `{"channel", "ts"}` pair `Client#post_message` returned.
        sig { params(store: Registry::Store, run_id: String, posted: T::Hash[String, String], now: String).void }
        def self.record_progress(store, run_id:, posted:, now:)
          detail = { "channel" => posted.fetch("channel"), "ts" => posted.fetch("ts") }
          store.record_audit(Registry::AuditEvent.new(run_id: run_id, kind: PROGRESS_KIND, detail: detail,
                                                      created_at: now))
        end

        # `{"channel", "ts"}` of the message already posted for `key`, if any.
        sig { params(store: Registry::Store, run_id: String, key: String).returns(T.nilable(T::Hash[String, String])) }
        def self.posted_for(store, run_id, key)
          event = store.audit_for_run(run_id).find { |e| e.kind == POSTED_KIND && e.detail["key"] == key }
          return nil if event.nil?

          { "channel" => event.detail["channel"].to_s, "ts" => event.detail["ts"].to_s }
        end

        sig do
          params(store: Registry::Store, run_id: String, key: String, posted: T::Hash[String, String], now: String).void
        end
        def self.record_posted(store, run_id:, key:, posted:, now:)
          detail = { "key" => key, "channel" => posted.fetch("channel"), "ts" => posted.fetch("ts") }
          store.record_audit(Registry::AuditEvent.new(run_id: run_id, kind: POSTED_KIND, detail: detail,
                                                      created_at: now))
        end

        sig { params(store: Registry::Store, run_id: String).returns(T.nilable(Registry::AuditEvent)) }
        def self.thread_event(store, run_id)
          store.audit_for_run(run_id).find { |e| e.kind == THREAD_KIND }
        end

        sig { params(store: Registry::Store).returns(T::Array[Registry::RunRecord]) }
        def self.active_runs(store)
          runs = store.active_agent_versions.flat_map do |version|
            agent = Contracts::AgentRef.new(team: version.team, name: version.name)
            store.runs_for_agent(agent, statuses: ACTIVE_STATUSES)
          end
          runs.sort_by { |run| [run.started_at, run.run_id] }.reverse
        end
      end
    end
  end
end
