# typed: strict
# frozen_string_literal: true

require "digest"
require "securerandom"
require "fleet/contracts"

module Fleet
  module Registry
    # One run's bearer for the platform tool service mounts (`/mcp/<name>`, ADR-0011), as
    # the registry keeps it: the SHA-256 of the bearer, never the bearer itself, the run it
    # stands for, and the plan the run's sandbox was started with (a subagent's derived plan
    # included), which is where a mount reads the run's credential bindings and pinned
    # constraints.
    class MountTokenRecord < T::Struct
      include Contracts::Serializable

      const :digest, String
      const :run_id, String
      const :plan, Contracts::RunPlan
      const :created_at, String
      const :revoked_at, T.nilable(String), default: nil
    end

    # The run-scoped mount bearers (design §9.2, §10). Control mints one at `sandbox.start`
    # and revokes the run's at `sandbox.stop` and in the reaper's teardown; the mounts
    # resolve a presented bearer to its run. `MemoryMountTokens` backs tests and local runs.
    class MountTokens
      extend T::Sig
      extend T::Helpers

      abstract!

      # A fresh bearer (256 random bits, URL-safe) and its digest.
      sig { returns([String, String]) }
      def self.mint
        bearer = SecureRandom.urlsafe_base64(32)
        [bearer, digest(bearer)]
      end

      sig { params(bearer: String).returns(String) }
      def self.digest(bearer)
        Digest::SHA256.hexdigest(bearer)
      end

      # Records a minted bearer's digest for `run_id`. Idempotent on the digest.
      sig { abstract.params(record: MountTokenRecord).void }
      def issue(record); end

      # The live record for `bearer`, or nil when it is unknown or revoked.
      sig { abstract.params(bearer: String).returns(T.nilable(MountTokenRecord)) }
      def resolve(bearer); end

      # Revokes every live bearer of `run_id`; returns how many it revoked.
      sig { abstract.params(run_id: String, now: String).returns(Integer) }
      def revoke_run(run_id, now:); end
    end

    class MemoryMountTokens < MountTokens
      extend T::Sig

      sig { void }
      def initialize
        super
        @mutex = T.let(Mutex.new, Mutex)
        @records = T.let({}, T::Hash[String, MountTokenRecord])
      end

      sig { override.params(record: MountTokenRecord).void }
      def issue(record)
        @mutex.synchronize { @records[record.digest] ||= record }
      end

      sig { override.params(bearer: String).returns(T.nilable(MountTokenRecord)) }
      def resolve(bearer)
        record = @mutex.synchronize { @records[MountTokens.digest(bearer)] }
        record if record && record.revoked_at.nil?
      end

      sig { override.params(run_id: String, now: String).returns(Integer) }
      def revoke_run(run_id, now:)
        @mutex.synchronize do
          live = @records.values.select { |r| r.run_id == run_id && r.revoked_at.nil? }
          live.each { |r| @records[r.digest] = MountTokenRecord.from_hash(r.to_h.merge("revoked_at" => now)) }
          live.size
        end
      end
    end
  end
end
