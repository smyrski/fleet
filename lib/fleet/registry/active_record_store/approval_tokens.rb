# typed: strict
# frozen_string_literal: true

require "fleet/registry/approval_tokens"

module Fleet
  module Registry
    class ActiveRecordStore < Store
      # Single-use approval tokens in the `approval_tokens` table (Registry::ApprovalTokens):
      # one row per approval, the token by digest only. Consumption is one conditional
      # UPDATE (`consumed_at IS NULL` and every bound column matching), so two concurrent uses
      # cannot both win.
      class ApprovalTokens < Registry::ApprovalTokens
        extend T::Sig

        sig { override.params(record: ApprovalTokenRecord).returns(T::Boolean) }
        def issue(record)
          ::Registry::ApprovalToken.transaction do
            rows = ::Registry::ApprovalToken.where(approval_id: record.approval_id)
            next false if rows.where.not(consumed_at: nil).exists?

            rows.delete_all
            ::Registry::ApprovalToken.insert(record.serialize)
            true
          end
        end

        sig do
          override.params(token: String, run_id: String, call_id: String, tool: String, args_digest: String,
                          key: String, now: String).returns(T.nilable(Consumption))
        end
        def consume(token:, run_id:, call_id:, tool:, args_digest:, key:, now:) # rubocop:disable Metrics/ParameterLists
          bound = ::Registry::ApprovalToken.where(digest: Registry::ApprovalTokens.digest(token), run_id: run_id,
                                                  call_id: call_id, tool: tool, args_digest: args_digest,
                                                  revoked_at: nil)
          won = bound.where(consumed_at: nil).where("expires_at > ?", now)
                     .update_all(consumed_at: now, consumed_key: key)
          return Consumption.new(status: FRESH) if won == 1

          again = bound.find_by(consumed_key: key)
          again.nil? ? nil : Consumption.new(status: RETRY, result: again.attributes["result"])
        end

        sig { override.params(token: String, key: String, result: String).void }
        def record_result(token:, key:, result:)
          ::Registry::ApprovalToken.where(digest: Registry::ApprovalTokens.digest(token), consumed_key: key)
                                   .update_all(result: result)
        end

        sig { override.params(run_id: String, now: String).returns(Integer) }
        def revoke_run(run_id, now:)
          ::Registry::ApprovalToken.where(run_id: run_id, consumed_at: nil, revoked_at: nil)
                                   .update_all(revoked_at: now)
        end
      end
    end
  end
end
