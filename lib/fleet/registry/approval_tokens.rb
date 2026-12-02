# typed: strict
# frozen_string_literal: true

require "digest"
require "json"
require "securerandom"
require "sorbet-runtime"
require "fleet/contracts"

module Fleet
  module Registry
    # One approval token as the registry keeps it (ADR-0011, design §10 principle 4): the
    # SHA-256 of the token, never the token, and what it is bound to. `consumed_key` is the
    # idempotency key of the tool call that consumed it, and `result` what that call
    # returned, so a retry of the same activity attempt gets the same answer.
    class ApprovalTokenRecord < T::Struct
      include Contracts::Serializable

      const :digest, String
      const :approval_id, String
      const :run_id, String
      const :call_id, String
      const :tool, String
      const :args_digest, String
      const :issued_at, String
      const :expires_at, String
      const :consumed_at, T.nilable(String), default: nil
      const :consumed_key, T.nilable(String), default: nil
      const :result, T.nilable(String), default: nil
      const :revoked_at, T.nilable(String), default: nil
    end

    # Single-use approval tokens. When a person grants a tool call's approval, control issues
    # an opaque token bound to the run, the call id, the tool and a digest of the call's
    # arguments (pinned ones aside); it travels with that one call to the tool service, which
    # consumes it with one compare-and-set (`consumed_at` is set only where it is still unset
    # and everything matches). A second use is refused. A Temporal retry of the same activity
    # attempt carries the same idempotency key and gets the same outcome (`RETRY`, with the
    # result the first attempt recorded); any other key is refused. A token expires with the
    # approval's timeout or the run's end, whichever comes first.
    class ApprovalTokens
      extend T::Sig
      extend T::Helpers

      abstract!

      FRESH = "fresh"
      RETRY = "retry"

      # The outcome of a consumption: FRESH the first time, RETRY for the same idempotency key
      # again (with the result the first attempt recorded, if any).
      class Consumption < T::Struct
        const :status, String
        const :result, T.nilable(String), default: nil
      end

      # A fresh token (256 random bits, URL-safe) and its digest.
      sig { returns([String, String]) }
      def self.mint
        token = SecureRandom.urlsafe_base64(32)
        [token, digest(token)]
      end

      sig { params(token: String).returns(String) }
      def self.digest(token)
        Digest::SHA256.hexdigest(token)
      end

      # The digest of a call's arguments without the pinned ones, keys sorted at every level,
      # so the workflow and the tool service agree whatever order the JSON arrived in.
      sig { params(arguments: T::Hash[T.untyped, T.untyped], pinned: T::Array[String]).returns(String) }
      def self.args_digest(arguments, pinned)
        plain = JSON.parse(JSON.generate(arguments)).except(*pinned)
        Digest::SHA256.hexdigest(JSON.generate(canonical(plain)))
      end

      sig { params(value: T.untyped).returns(T.untyped) }
      def self.canonical(value)
        case value
        when Hash then value.keys.sort.to_h { |k| [k, canonical(value[k])] }
        when Array then value.map { |v| canonical(v) }
        else value
        end
      end
      private_class_method :canonical

      # Records `record`, replacing an unconsumed token of the same approval (a retried issue
      # hands out a fresh token and the earlier one stops working). Returns false, issuing
      # nothing, when the approval's token was already consumed.
      sig { abstract.params(record: ApprovalTokenRecord).returns(T::Boolean) }
      def issue(record); end

      # Consumes `token` for this call, or nil when it is unknown, revoked, expired, bound to
      # something else, or already consumed under another key.
      sig do
        abstract.params(token: String, run_id: String, call_id: String, tool: String, args_digest: String,
                        key: String, now: String).returns(T.nilable(Consumption))
      end
      def consume(token:, run_id:, call_id:, tool:, args_digest:, key:, now:); end # rubocop:disable Metrics/ParameterLists

      # Keeps what the consuming call returned, for a retry of the same attempt.
      sig { abstract.params(token: String, key: String, result: String).void }
      def record_result(token:, key:, result:); end

      # Ends every unconsumed token of `run_id`; returns how many.
      sig { abstract.params(run_id: String, now: String).returns(Integer) }
      def revoke_run(run_id, now:); end
    end

    class MemoryApprovalTokens < ApprovalTokens
      extend T::Sig

      sig { void }
      def initialize
        super
        @mutex = T.let(Mutex.new, Mutex)
        @records = T.let({}, T::Hash[String, ApprovalTokenRecord])
      end

      sig { override.params(record: ApprovalTokenRecord).returns(T::Boolean) }
      def issue(record)
        @mutex.synchronize do
          same = @records.values.select { |r| r.approval_id == record.approval_id }
          next false if same.any?(&:consumed_at)

          same.each { |r| @records.delete(r.digest) }
          @records[record.digest] = record
          true
        end
      end

      sig do
        override.params(token: String, run_id: String, call_id: String, tool: String, args_digest: String,
                        key: String, now: String).returns(T.nilable(Consumption))
      end
      def consume(token:, run_id:, call_id:, tool:, args_digest:, key:, now:) # rubocop:disable Metrics/ParameterLists
        @mutex.synchronize do
          record = @records[ApprovalTokens.digest(token)]
          bound = { "run_id" => run_id, "call_id" => call_id, "tool" => tool, "args_digest" => args_digest }
          next nil if record.nil? || !record.revoked_at.nil? || bound.any? { |k, v| record.to_h[k] != v }

          if record.consumed_at.nil?
            next nil unless record.expires_at > now

            @records[record.digest] = with(record, "consumed_at" => now, "consumed_key" => key)
            next Consumption.new(status: FRESH)
          end
          record.consumed_key == key ? Consumption.new(status: RETRY, result: record.result) : nil
        end
      end

      sig { override.params(token: String, key: String, result: String).void }
      def record_result(token:, key:, result:)
        @mutex.synchronize do
          record = @records[ApprovalTokens.digest(token)]
          @records[record.digest] = with(record, "result" => result) if record && record.consumed_key == key
        end
      end

      sig { override.params(run_id: String, now: String).returns(Integer) }
      def revoke_run(run_id, now:)
        @mutex.synchronize do
          live = @records.values.select { |r| r.run_id == run_id && r.consumed_at.nil? && r.revoked_at.nil? }
          live.each { |r| @records[r.digest] = with(r, "revoked_at" => now) }
          live.size
        end
      end

      private

      sig { params(record: ApprovalTokenRecord, changes: T::Hash[String, String]).returns(ApprovalTokenRecord) }
      def with(record, changes)
        ApprovalTokenRecord.from_hash(record.to_h.merge(changes))
      end
    end
  end
end
