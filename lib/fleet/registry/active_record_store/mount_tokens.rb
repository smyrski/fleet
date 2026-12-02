# typed: strict
# frozen_string_literal: true

require "json"
require "fleet/registry/mount_tokens"

module Fleet
  module Registry
    class ActiveRecordStore < Store
      # Run-scoped mount bearers in the `mount_tokens` table (Registry::MountTokens): one row
      # per bearer digest, the run's plan as JSON, revoked by setting `revoked_at`.
      class MountTokens < Registry::MountTokens
        extend T::Sig

        sig { override.params(record: MountTokenRecord).void }
        def issue(record)
          ::Registry::MountToken.insert({ "digest" => record.digest, "run_id" => record.run_id,
                                          "plan" => JSON.generate(record.plan.to_h),
                                          "created_at" => record.created_at, "revoked_at" => record.revoked_at })
        end

        sig { override.params(bearer: String).returns(T.nilable(MountTokenRecord)) }
        def resolve(bearer)
          row = ::Registry::MountToken.find_by(digest: Registry::MountTokens.digest(bearer), revoked_at: nil)
          return nil if row.nil?

          attributes = row.attributes
          MountTokenRecord.from_hash(attributes.slice("digest", "run_id", "created_at", "revoked_at")
                                               .merge("plan" => JSON.parse(attributes.fetch("plan"))))
        end

        sig { override.params(run_id: String, now: String).returns(Integer) }
        def revoke_run(run_id, now:)
          ::Registry::MountToken.where(run_id: run_id, revoked_at: nil).update_all(revoked_at: now)
        end
      end
    end
  end
end
