# typed: strict
# frozen_string_literal: true

require "digest"
require "fleet/registry/store"
require "fleet/registry/memory_ledger"
require "fleet/registry/memory_releases"
require "fleet/registry/memory_streams"
require "fleet/registry/memory_lineage"
require "fleet/registry/memory_scan"
require "fleet/registry/memory_tokens"

module Fleet
  module Registry
    # Thread-safe in-memory registry for tests and `fleet run --local`.
    class MemoryStore < Store
      extend T::Sig
      include MemoryTokens

      sig { void }
      def initialize
        super
        @mutex = T.let(Mutex.new, Mutex)
        @agents = T.let([], T::Array[AgentVersionRecord])
        @triggers = T.let([], T::Array[TriggerEventRecord])
        @runs = T.let({}, T::Hash[String, RunRecord])
        @messages = T.let(Hash.new { |h, k| h[k] = [] }, T::Hash[String, T::Array[MessageRecord]])
        @tool_calls = T.let({}, T::Hash[String, ToolCallRecord])
        @costs = T.let([], T::Array[CostRecord])
        @approvals = T.let({}, T::Hash[String, ApprovalRecord])
        @audit = T.let([], T::Array[AuditEvent])
        @blobs = T.let({}, T::Hash[String, String])
        @ledger = T.let(MemoryLedger.new(store: self), MemoryLedger)
      end

      sig { override.returns(Ledger) }
      attr_reader :ledger

      sig { override.returns(Releases) }
      def releases = @mutex.synchronize { @releases ||= T.let(MemoryReleases.new(store: self), T.nilable(Releases)) }

      sig { override.returns(Streams) }
      def streams = @mutex.synchronize { @streams ||= T.let(MemoryStreams.new(store: self), T.nilable(MemoryStreams)) }

      sig { override.params(record: AgentVersionRecord).void }
      def register_agent_version(record)
        @mutex.synchronize do
          @agents.reject! do |a|
            a.team == record.team && a.name == record.name && a.bundle_hash == record.bundle_hash
          end
          if record.active
            @agents.map! do |a|
              same_agent = a.team == record.team && a.name == record.name
              same_agent ? AgentVersionRecord.from_hash(a.to_h.merge("active" => false)) : a
            end
          end
          @agents << record
        end
      end

      sig { override.params(agent: Contracts::AgentRef, bundle_hash: T.nilable(String)).returns(T.nilable(AgentVersionRecord)) }
      def find_agent_version(agent, bundle_hash: nil)
        @mutex.synchronize do
          @agents.find do |a|
            a.team == agent.team && a.name == agent.name && (bundle_hash ? a.bundle_hash == bundle_hash : a.active)
          end
        end
      end

      sig { override.returns(T::Array[AgentVersionRecord]) }
      def active_agent_versions = @mutex.synchronize { @agents.select(&:active) }

      sig { override.params(record: TriggerEventRecord).void }
      def record_trigger_event(record)
        @mutex.synchronize do
          @triggers.reject! { |t| t.event.id == record.event.id }
          @triggers << record
        end
      end

      sig { returns(T::Array[TriggerEventRecord]) }
      def trigger_events = @mutex.synchronize { @triggers.dup }

      sig { override.params(record: RunRecord).void }
      def create_run(record) = @mutex.synchronize { @runs[record.run_id] ||= record }

      sig { override.params(run_id: String).returns(T.nilable(RunRecord)) }
      def get_run(run_id) = @mutex.synchronize { @runs[run_id] }

      sig { override.params(run_id: String, changes: T::Hash[Symbol, T.untyped]).returns(RunRecord) }
      def update_run(run_id, changes)
        @mutex.synchronize do
          current = @runs[run_id] or raise KeyError, "unknown run #{run_id}"
          updated = RunRecord.from_hash(current.to_h.merge(changes.transform_keys(&:to_s)))
          @runs[run_id] = updated
        end
      end

      sig { override.params(agent: Contracts::AgentRef, statuses: T::Array[String]).returns(T::Array[RunRecord]) }
      def runs_for_agent(agent, statuses: [])
        @mutex.synchronize do
          @runs.values.select do |r|
            r.agent.team == agent.team && r.agent.name == agent.name && (statuses.empty? || statuses.include?(r.status))
          end
        end
      end

      sig { override.params(run_id: String).returns(T::Array[RunRecord]) }
      def child_runs(run_id)
        @mutex.synchronize { MemoryLineage.children(@runs, run_id).sort_by { |r| [r.started_at, r.run_id] } }
      end

      sig { override.params(after: T.nilable(RunKey), limit: Integer).returns(T::Array[RunRecord]) }
      def active_runs(after:, limit:) = @mutex.synchronize { MemoryScan.active(@runs.values, after, limit) }

      sig { override.params(after: T.nilable(RunKey), through: String, limit: Integer).returns(T::Array[RunRecord]) }
      def finished_runs(after:, through:, limit:)
        @mutex.synchronize { MemoryScan.finished(@runs.values, after, through, limit) }
      end

      sig { override.params(record: MessageRecord).void }
      def append_message(record)
        @mutex.synchronize do
          list = T.must(@messages[record.run_id])
          list << record unless list.any? { |m| m.id == record.id }
        end
      end

      sig { override.params(run_id: String, epoch: T.nilable(Integer)).returns(T::Array[MessageRecord]) }
      def messages(run_id, epoch: nil)
        @mutex.synchronize do
          list = T.must(@messages[run_id]).sort_by { |m| [m.epoch, m.seq] }
          epoch ? list.select { |m| m.epoch == epoch } : list
        end
      end

      sig { override.params(record: ToolCallRecord).void }
      def record_tool_call(record)
        @mutex.synchronize { @tool_calls[record.idempotency_key] = record }
      end

      sig { override.params(idempotency_key: String).returns(T.nilable(ToolCallRecord)) }
      def find_tool_call(idempotency_key)
        @mutex.synchronize { @tool_calls[idempotency_key] }
      end

      sig { override.params(run_id: String).returns(T::Array[ToolCallRecord]) }
      def tool_calls_for_run(run_id)
        calls = @mutex.synchronize { @tool_calls.values.select { |c| c.run_id == run_id } }
        calls.sort_by.with_index { |c, i| [c.turn, i] }
      end

      sig { override.params(record: CostRecord).void }
      def record_cost(record)
        @mutex.synchronize do
          @costs.reject! { |c| c.run_id == record.run_id && c.turn == record.turn && c.model == record.model }
          @costs << record
        end
      end

      # The run's own cost rows by turn (Releases#costs_for_run).
      sig { params(run_id: String).returns(T::Array[CostRecord]) }
      def costs_for_run(run_id)
        @mutex.synchronize { @costs.select { |c| c.run_id == run_id }.sort_by(&:turn) }
      end

      sig { override.params(run_id: String).returns(Integer) }
      def spend_for_run(run_id)
        @mutex.synchronize do
          subtree = MemoryLineage.subtree_ids(@runs, run_id)
          @costs.select { |c| subtree.include?(c.run_id) || c.root_run_id == run_id }.sum(0, &:cost_usd_micros)
        end
      end

      sig { override.params(agent: Contracts::AgentRef, since: String).returns(Integer) }
      def spend_for_agent(agent, since:)
        @mutex.synchronize do
          @costs.select do |c|
            c.agent.team == agent.team && c.agent.name == agent.name && c.created_at >= since
          end
                .sum(0, &:cost_usd_micros)
        end
      end

      sig { override.params(record: ApprovalRecord).void }
      def record_approval(record)
        @mutex.synchronize { @approvals[record.request.id] = record }
      end

      sig { override.params(request_id: String).returns(T.nilable(ApprovalRecord)) }
      def find_approval(request_id)
        @mutex.synchronize { @approvals[request_id] }
      end

      sig { override.params(run_id: String).returns(T::Array[ApprovalRecord]) }
      def approvals_for_run(run_id)
        @mutex.synchronize { @approvals.values.select { |a| a.request.run_id == run_id }.sort_by(&:created_at) }
      end

      sig { override.params(decision: Contracts::ApprovalDecision).returns(T::Boolean) }
      def decide_approval(decision)
        @mutex.synchronize do
          record = @approvals[decision.request_id]
          next false if record.nil? || record.decision

          @approvals[decision.request_id] = ApprovalRecord.new(request: record.request, decision: decision,
                                                               created_at: record.created_at)
          true
        end
      end

      sig { override.params(request: Contracts::ApprovalRequest).returns(T::Boolean) }
      def renew_approval(request)
        @mutex.synchronize do
          record = @approvals[request.id]
          next false if record.nil? || record.decision

          @approvals[request.id] = ApprovalRecord.new(request: request, created_at: record.created_at)
          true
        end
      end

      sig { override.params(event: AuditEvent).void }
      def record_audit(event)
        @mutex.synchronize { @audit << event }
      end

      sig { override.params(run_id: String).returns(T::Array[AuditEvent]) }
      def audit_for_run(run_id)
        @mutex.synchronize { @audit.select { |e| e.run_id == run_id } }
      end

      sig { override.params(event: AuditEvent).returns(T::Boolean) }
      def record_audit_once(event)
        once!(event)
        @mutex.synchronize do
          next false if @audit.any? { |e| e.run_id == event.run_id && e.kind == event.kind }

          @audit << event
          true
        end
      end

      sig { override.params(bytes: String, content_type: String).returns(String) }
      def put_blob(bytes, content_type: "application/octet-stream")
        ref = "blob:#{Digest::SHA256.hexdigest(bytes)}"
        @mutex.synchronize { @blobs[ref] = bytes }
        ref
      end

      sig { override.params(ref: String).returns(T.nilable(String)) }
      def get_blob(ref)
        @mutex.synchronize { @blobs[ref] }
      end
    end
  end
end
