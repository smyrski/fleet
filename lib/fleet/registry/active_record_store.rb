# typed: strict
# frozen_string_literal: true

require "digest"
require "fleet/registry/store"
require "fleet/registry/active_record_store/rows"
require "fleet/registry/active_record_store/ledger"
require "fleet/registry/active_record_store/lineage"
require "fleet/registry/active_record_store/releases"
require "fleet/registry/active_record_store/streams"
require "fleet/registry/active_record_store/run_scans"
require "fleet/registry/active_record_store/siem_feed"
require "fleet/registry/active_record_store/chargeback_book"
require "fleet/registry/active_record_store/chargeback_feed"
require "fleet/registry/active_record_store/mount_tokens"
require "fleet/registry/active_record_store/approval_tokens"

module Fleet
  module Registry
    # Registry backed by the Rails application's ActiveRecord models (app/models/registry):
    # Postgres in deployments, SQLite in test. Every write is idempotent on its natural key
    # (design §4) so Temporal activity retries are safe, matching `MemoryStore` exactly.
    # Rows are handled as attribute hashes so the store needs no generated model methods.
    # Writes go through insert/update_all on purpose: the models declare no validations and
    # the natural keys are enforced by the schema.
    class ActiveRecordStore < Store
      extend T::Sig

      # For processes outside the Rails server (the control worker): points ActiveRecord at
      # `url` unless a connection is already configured, and returns a store.
      sig { params(url: String).returns(ActiveRecordStore) }
      def self.connect(url)
        ActiveRecord::Base.establish_connection(url) unless ActiveRecord::Base.connected?
        new
      end

      sig { override.returns(Registry::Ledger) }
      def ledger
        @ledger ||= T.let(Ledger.new, T.nilable(Ledger))
      end

      sig { override.returns(Registry::Releases) }
      def releases
        @releases ||= T.let(Releases.new(store: self), T.nilable(Releases))
      end

      sig { override.returns(Registry::MountTokens) }
      def mount_tokens
        @mount_tokens ||= T.let(MountTokens.new, T.nilable(MountTokens))
      end

      sig { override.returns(Registry::ApprovalTokens) }
      def approval_tokens
        @approval_tokens ||= T.let(ApprovalTokens.new, T.nilable(ApprovalTokens))
      end

      sig { override.returns(Registry::Streams) }
      def streams
        @streams ||= T.let(Streams.new, T.nilable(Streams))
      end

      # ---- agents

      sig { override.params(record: AgentVersionRecord).void }
      def register_agent_version(record)
        ::Registry::AgentVersion.transaction do
          ::Registry::AgentVersion.where(team: record.team, name: record.name, bundle_hash: record.bundle_hash)
                                  .delete_all
          if record.active
            ::Registry::AgentVersion.where(team: record.team, name: record.name).update_all(active: false)
          end
          ::Registry::AgentVersion.create!(Rows.agent_version_row(record))
        end
      end

      sig { override.params(agent: Contracts::AgentRef, bundle_hash: T.nilable(String)).returns(T.nilable(AgentVersionRecord)) }
      def find_agent_version(agent, bundle_hash: nil)
        scope = ::Registry::AgentVersion.where(team: agent.team, name: agent.name)
        scope = bundle_hash ? scope.where(bundle_hash: bundle_hash) : scope.where(active: true)
        row = scope.order(:id).first
        row.nil? ? nil : Rows.agent_version(row.attributes)
      end

      sig { override.returns(T::Array[AgentVersionRecord]) }
      def active_agent_versions
        ::Registry::AgentVersion.where(active: true).order(:id).map { |row| Rows.agent_version(row.attributes) }
      end

      # ---- triggers

      sig { override.params(record: TriggerEventRecord).void }
      def record_trigger_event(record)
        ::Registry::TriggerEvent.transaction do
          ::Registry::TriggerEvent.where(event_id: record.event.id).delete_all
          ::Registry::TriggerEvent.create!(Rows.trigger_event_row(record))
        end
      end

      sig { returns(T::Array[TriggerEventRecord]) }
      def trigger_events
        ::Registry::TriggerEvent.order(:received_at, :event_id).map { |row| Rows.trigger_event(row.attributes) }
      end

      # ---- runs

      sig { override.params(record: RunRecord).void }
      def create_run(record)
        ::Registry::Run.insert(Rows.run_row(record)) # ON CONFLICT DO NOTHING
      end

      sig { override.params(run_id: String).returns(T.nilable(RunRecord)) }
      def get_run(run_id)
        row = ::Registry::Run.find_by(run_id: run_id)
        row.nil? ? nil : Rows.run(row.attributes)
      end

      sig { override.params(run_id: String, changes: T::Hash[Symbol, T.untyped]).returns(RunRecord) }
      def update_run(run_id, changes)
        ::Registry::Run.transaction do
          current = get_run(run_id) or raise KeyError, "unknown run #{run_id}"
          updated = RunRecord.from_hash(current.to_h.merge(changes.transform_keys(&:to_s)))
          ::Registry::Run.where(run_id: run_id).update_all(Rows.run_row(updated))
          updated
        end
      end

      sig { override.params(agent: Contracts::AgentRef, statuses: T::Array[String]).returns(T::Array[RunRecord]) }
      def runs_for_agent(agent, statuses: [])
        scope = ::Registry::Run.where(team: agent.team, name: agent.name)
        scope = scope.where(status: statuses) unless statuses.empty?
        scope.order(:started_at, :run_id).map { |row| Rows.run(row.attributes) }
      end

      sig { override.params(run_id: String).returns(T::Array[RunRecord]) }
      def child_runs(run_id) = Lineage.children(run_id)

      sig { override.params(after: T.nilable(RunKey), limit: Integer).returns(T::Array[RunRecord]) }
      def active_runs(after:, limit:) = RunScans.active(after: after, limit: limit)

      sig { override.params(after: T.nilable(RunKey), through: String, limit: Integer).returns(T::Array[RunRecord]) }
      def finished_runs(after:, through:, limit:) = RunScans.finished(after: after, through: through, limit: limit)

      # ---- transcript

      sig { override.params(record: MessageRecord).void }
      def append_message(record)
        ::Registry::Message.insert(Rows.message_row(record))
      end

      sig { override.params(run_id: String, epoch: T.nilable(Integer)).returns(T::Array[MessageRecord]) }
      def messages(run_id, epoch: nil)
        scope = ::Registry::Message.where(run_id: run_id)
        scope = scope.where(epoch: epoch) if epoch
        scope.order(:epoch, :seq).map { |row| Rows.message(row.attributes) }
      end

      # ---- tool calls

      sig { override.params(record: ToolCallRecord).void }
      def record_tool_call(record)
        ::Registry::ToolCall.transaction do
          ::Registry::ToolCall.where(idempotency_key: record.idempotency_key).delete_all
          ::Registry::ToolCall.create!(Rows.tool_call_row(record))
        end
      end

      sig { override.params(idempotency_key: String).returns(T.nilable(ToolCallRecord)) }
      def find_tool_call(idempotency_key)
        row = ::Registry::ToolCall.find_by(idempotency_key: idempotency_key)
        row.nil? ? nil : Rows.tool_call(row.attributes)
      end

      sig { override.params(run_id: String).returns(T::Array[ToolCallRecord]) }
      def tool_calls_for_run(run_id)
        ::Registry::ToolCall.where(run_id: run_id).order(:turn, :created_at).map { |row| Rows.tool_call(row.attributes) }
      end

      # ---- cost

      # A retry replaces the row, unless a closed chargeback month already billed it
      # (`billed_period`): a billed row never changes, so the retry's insert is the one that
      # loses (ON CONFLICT DO NOTHING on the natural key) and the statement stays exact.
      sig { override.params(record: CostRecord).void }
      def record_cost(record)
        ::Registry::Cost.transaction do
          ::Registry::Cost.where(run_id: record.run_id, turn: record.turn, model: record.model, billed_period: nil)
                          .delete_all
          ::Registry::Cost.insert(Rows.cost_row(record))
        end
      end

      sig { override.params(run_id: String).returns(Integer) }
      def spend_for_run(run_id) = Lineage.subtree_spend(run_id)

      sig { override.params(agent: Contracts::AgentRef, since: String).returns(Integer) }
      def spend_for_agent(agent, since:)
        costs = ::Registry::Cost.where(team: agent.team, name: agent.name).where(created_at: since..)
        self.class.micros_sum(costs, :cost_usd_micros)
      end

      # `SUM(column)` over a bigint micro-USD column, computed by the database in integer
      # arithmetic (Postgres widens a bigint sum to numeric, never to a float); 0 when no
      # row matches.
      sig { params(relation: T.untyped, column: Symbol).returns(Integer) }
      def self.micros_sum(relation, column)
        Integer(relation.sum(column))
      end

      # ---- approvals

      sig { override.params(record: ApprovalRecord).void }
      def record_approval(record)
        ::Registry::Approval.transaction do
          ::Registry::Approval.where(request_id: record.request.id).delete_all
          ::Registry::Approval.create!(Rows.approval_row(record))
        end
      end

      sig { override.params(request_id: String).returns(T.nilable(ApprovalRecord)) }
      def find_approval(request_id)
        row = ::Registry::Approval.find_by(request_id: request_id)
        row.nil? ? nil : Rows.approval(row.attributes)
      end

      sig { override.params(run_id: String).returns(T::Array[ApprovalRecord]) }
      def approvals_for_run(run_id)
        ::Registry::Approval.where(run_id: run_id).order(:created_at).map { |row| Rows.approval(row.attributes) }
      end

      # One UPDATE ... WHERE request_id = ? AND decision IS NULL: under Postgres's row lock a
      # concurrent writer re-checks the condition after the first commits, so only one wins.
      sig { override.params(decision: Contracts::ApprovalDecision).returns(T::Boolean) }
      def decide_approval(decision) # rubocop:disable Naming/PredicateMethod -- a write that reports whether it won
        ::Registry::Approval.where(request_id: decision.request_id, decision: nil)
                            .update_all(decision: JSON.generate(decision.serialize)) == 1
      end

      sig { override.params(request: Contracts::ApprovalRequest).returns(T::Boolean) }
      def renew_approval(request) # rubocop:disable Naming/PredicateMethod -- a write that reports whether it won
        ::Registry::Approval.where(request_id: request.id, decision: nil)
                            .update_all(request: JSON.generate(request.serialize)) == 1
      end

      # ---- audit

      sig { override.params(event: AuditEvent).void }
      def record_audit(event)
        ::Registry::AuditEvent.create!(Rows.audit_row(event))
      end

      sig { override.params(run_id: String).returns(T::Array[AuditEvent]) }
      def audit_for_run(run_id)
        ::Registry::AuditEvent.where(run_id: run_id).order(:id).map { |row| Rows.audit(row.attributes) }
      end

      # ON CONFLICT DO NOTHING against the kind's partial unique index
      # (index_audit_events_one_slack_thread_per_run): the insert that loses returns no row.
      sig { override.params(event: AuditEvent).returns(T::Boolean) }
      def record_audit_once(event) # rubocop:disable Naming/PredicateMethod -- a write that reports whether it won
        once!(event)
        !::Registry::AuditEvent.insert(Rows.audit_row(event), returning: [:id]).rows.empty?
      end

      # ---- blobs

      sig { override.params(bytes: String, content_type: String).returns(String) }
      def put_blob(bytes, content_type: "application/octet-stream")
        ref = "blob:#{Digest::SHA256.hexdigest(bytes)}"
        ::Registry::Blob.insert({ "ref" => ref, "content_type" => content_type, "bytes" => bytes })
        ref
      end

      sig { override.params(ref: String).returns(T.nilable(String)) }
      def get_blob(ref)
        row = ::Registry::Blob.find_by(ref: ref)
        row.nil? ? nil : String.new(row.attributes["bytes"])
      end
    end
  end
end
