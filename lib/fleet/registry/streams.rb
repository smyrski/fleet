# typed: strict
# frozen_string_literal: true

require "fleet/contracts"

module Fleet
  module Registry
    # Kinds of run stream events (design §17 "Live investigation view").
    module StreamKind
      TURN_STARTED = "turn_started"           # brain: a model call (one attempt) began
      TEXT_DELTA = "text_delta"               # brain: text the model wrote, batched
      TURN_COMPLETED = "turn_completed"       # brain: the attempt's message is in the transcript
      ATTEMPT_ABANDONED = "attempt_abandoned" # brain: a partial attempt the UI must discard
      TOOL_CALL_STARTED = "tool_call_started" # workflow: a call was dispatched or held for approval
      TOOL_RESULT = "tool_result"             # workflow: a call's final record
      FINDINGS_UPDATED = "findings_updated"   # workflow: report_findings stored a version
      SUBAGENT_STARTED = "subagent_started"   # workflow: a child run was prepared
      RUN_STATUS = "run_status"               # workflow: the run's status changed

      ALL = T.let([TURN_STARTED, TEXT_DELTA, TURN_COMPLETED, ATTEMPT_ABANDONED, TOOL_CALL_STARTED, TOOL_RESULT,
                   FINDINGS_UPDATED, SUBAGENT_STARTED, RUN_STATUS].freeze, T::Array[String])
    end

    # One row of a run's stream. `seq` increases by one per event within a run, with no
    # gaps among committed rows (see Streams#append). `attempt` names the model-call attempt
    # that wrote a brain event (`<workflow run id>:<activity id>:<attempt>.<try>`).
    class StreamEvent < T::Struct
      include Contracts::Serializable

      const :run_id, String
      const :seq, Integer
      const :kind, String
      const :attempt, T.nilable(String), default: nil
      const :payload, T::Hash[String, T.untyped], default: {}
      const :created_at_ms, Integer
    end

    # An event to append; `dedupe_key` makes a retried writer's append a no-op.
    class NewStreamEvent < T::Struct
      const :kind, String
      const :payload, T::Hash[String, T.untyped], default: {}
      const :attempt, T.nilable(String), default: nil
      const :dedupe_key, T.nilable(String), default: nil
    end

    # One version of a run's findings (Fleet::Findings), written by report_findings.
    class FindingsRecord < T::Struct
      include Contracts::Serializable

      const :run_id, String
      const :version, Integer
      const :idempotency_key, String
      const :findings, T::Hash[String, T.untyped]
      const :turn, Integer, default: 0
      const :tool_call_id, T.nilable(String), default: nil
      const :created_at, String
    end

    # The live side of a run (design §17): an append-only, per-run ordered event log that
    # the run page's SSE endpoint replays by `seq` (so a reconnect resumes exactly where it
    # stopped, with no LISTEN/NOTIFY), and the versioned findings. The stream is for
    # liveness; the transcript stays the canonical record, and finished runs' stream rows
    # are pruned while their findings are kept.
    class Streams
      extend T::Sig
      extend T::Helpers

      abstract!

      # Appends `events` to the run's stream in order and returns the rows written. Events
      # whose dedupe key the run already has (a retried activity) are skipped. Concurrent
      # writers to one run serialize on the run's stream head, so seqs are handed out in
      # commit order: a reader that has seen seq n has seen every committed seq below it.
      sig { abstract.params(run_id: String, events: T::Array[NewStreamEvent], now_ms: Integer).returns(T::Array[StreamEvent]) }
      def append(run_id, events, now_ms:); end

      # The run's events with seq > after_seq, oldest first, at most `limit`.
      sig { abstract.params(run_id: String, after_seq: Integer, limit: Integer).returns(T::Array[StreamEvent]) }
      def after(run_id, after_seq:, limit:); end

      # Deletes up to `limit` stream rows of runs that finished at or before `finished_before`
      # (ISO8601); returns how many. Findings are kept.
      sig { abstract.params(finished_before: String, limit: Integer).returns(Integer) }
      def prune(finished_before:, limit:); end

      # Stores a findings version unless one with the same idempotency key exists (then that
      # one is returned): version numbers go 1, 2, ... per run.
      sig do
        abstract.params(run_id: String, idempotency_key: String, findings: T::Hash[String, T.untyped], turn: Integer,
                        tool_call_id: T.nilable(String), created_at: String).returns(FindingsRecord)
      end
      def record_findings(run_id:, idempotency_key:, findings:, turn:, tool_call_id:, created_at:); end # rubocop:disable Metrics/ParameterLists

      # Every version of the run's findings, oldest first.
      sig { abstract.params(run_id: String).returns(T::Array[FindingsRecord]) }
      def findings(run_id); end

      # The newest version per run, for runs that have one.
      sig { abstract.params(run_ids: T::Array[String]).returns(T::Hash[String, FindingsRecord]) }
      def latest_findings(run_ids); end
    end
  end
end
