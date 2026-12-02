# typed: strict
# frozen_string_literal: true

require "fleet/registry/ledger"
require "fleet/registry/active_record_store/rows"

module Fleet
  module Registry
    class ActiveRecordStore < Store
      # The database ledger (design §8.8a). Each natural key has a row in `counters` that is
      # taken with `SELECT ... FOR UPDATE` for the duration of a decision, so replicas
      # serialize on the agent (quotas, admission), the cursor key, or the rate-limit key
      # rather than on process memory. On SQLite (development, tests) the lock is a no-op
      # and the transaction serializes instead.
      class Ledger < Registry::Ledger
        extend T::Sig

        # The decision holds up to three row locks, always taken in this order: the
        # platform's (`quota:platform`, only with a platform cap), the team's
        # (`quota:team:<team>`, only with a team cap), then the agent's (`quota:<team>/<name>`).
        # A fixed order means two reservations never wait on each other in a cycle, and every
        # reservation checked against a cap holds that cap's lock while it sums and inserts,
        # so concurrent admissions across a team's agents (or across the platform) cannot
        # both fit under the last of a cap. A reservation without a cap (a `critical`
        # trigger bypassing it) skips that lock and can land beside a concurrent capped
        # check; such runs are exempt from that cap anyway.
        sig do
          override.params(agent: Contracts::AgentRef, run_id: String, amount_usd_micros: Integer, caps: QuotaCaps,
                          now: String).returns(QuotaDecision)
        end
        def reserve_quota(agent:, run_id:, amount_usd_micros:, caps:, now:)
          ::Registry::QuotaEntry.transaction do
            lock("quota:platform") if caps.platform_daily_micros
            lock("quota:team:#{agent.team}") if caps.team?
            lock("quota:#{agent}")
            usage = quota_usage(agent: agent, now: now)
            next QuotaDecision.new(ok: true, reason: "already reserved", usage: usage) if entry_exists?(run_id)

            reason = Registry::Ledger.cap_exceeded(usage, amount_usd_micros, caps, team: agent.team)
            next QuotaDecision.new(ok: false, reason: reason, usage: usage) if reason

            ::Registry::QuotaEntry.create!("run_id" => run_id, "team" => agent.team, "name" => agent.name,
                                           "amount_usd_micros" => amount_usd_micros, "settled" => false,
                                           "created_at" => now)
            QuotaDecision.new(ok: true, usage: usage)
          end
        end

        sig { override.params(run_id: String, actual_usd_micros: Integer).returns(T::Boolean) }
        def settle_quota(run_id:, actual_usd_micros:) # rubocop:disable Naming/PredicateMethod
          ::Registry::QuotaEntry.where(run_id: run_id)
                                .update_all(amount_usd_micros: actual_usd_micros, settled: true).positive?
        end

        # Each figure is a `SUM(amount_usd_micros)` over a bigint column: the database adds
        # integers, so the total is exact however many rows it covers.
        sig { override.params(agent: Contracts::AgentRef, now: String).returns(QuotaUsage) }
        def quota_usage(agent:, now:)
          today = ::Registry::QuotaEntry.where(created_at: Registry::Ledger.day_start(now)..)
          mine = ::Registry::QuotaEntry.where(team: agent.team, name: agent.name)
          team = team_quota_usage(team: agent.team, now: now)
          QuotaUsage.new(
            daily_usd_micros: micros(today.where(team: agent.team, name: agent.name)),
            monthly_usd_micros: micros(mine.where(created_at: Registry::Ledger.month_start(now)..)),
            reserved_usd_micros: micros(mine.where(settled: false)),
            team_daily_usd_micros: team.daily_usd_micros, team_monthly_usd_micros: team.monthly_usd_micros,
            platform_daily_usd_micros: micros(today)
          )
        end

        # Settled spend plus open reservations of every agent of the team, by the
        # `(team, created_at)` index.
        sig { override.params(team: String, now: String).returns(TeamUsage) }
        def team_quota_usage(team:, now:)
          ours = ::Registry::QuotaEntry.where(team: team)
          TeamUsage.new(daily_usd_micros: micros(ours.where(created_at: Registry::Ledger.day_start(now)..)),
                        monthly_usd_micros: micros(ours.where(created_at: Registry::Ledger.month_start(now)..)))
        end

        # The receipt is claimed before the count so a duplicate wins over a full agent; a
        # full agent hands the fresh receipt back inside the same transaction.
        sig do
          override.params(record: RunRecord, max_parallel: Integer, now_ms: Integer, window_ms: Integer)
                  .returns(Admission)
        end
        def admit_run(record, max_parallel:, now_ms:, window_ms:)
          ::Registry::Run.transaction do
            lock("admission:#{record.agent}")
            next Admission.new(status: Admission::ADMITTED) if ::Registry::Run.exists?(run_id: record.run_id)

            owner = claim_receipt(record, now_ms, window_ms)
            next Admission.new(status: Admission::DUPLICATE, owner_run_id: owner) if owner

            active = ::Registry::Run.where(team: record.agent.team, name: record.agent.name,
                                           status: ACTIVE_STATUSES).count
            if active >= max_parallel
              release_receipt(event_id: record.trigger_id, run_id: record.run_id)
              next Admission.new(status: Admission::FULL)
            end

            ::Registry::Run.create!(Rows.run_row(record))
            Admission.new(status: Admission::ADMITTED)
          end
        end

        # `SELECT ... FOR UPDATE` on the run filtered by status: a second caller blocks on the
        # row lock and, once the first commits, Postgres re-checks the filter against the
        # closed row and finds nothing, so the reservation is settled exactly once.
        #
        # A pending run's receipt is locked next (run row, then receipt: `redeliver` locks
        # only the receipt, so the two never wait on each other in a cycle). A receipt that a
        # re-sent event leased or consumed after `quiet_since_ms` keeps the run open.
        sig do
          override.params(run_id: String, from_status: String, outcome: Contracts::RunOutcome, finished_at: String,
                          quiet_since_ms: T.nilable(Integer)).returns(OrphanClose)
        end
        def close_orphaned_run(run_id:, from_status:, outcome:, finished_at:, quiet_since_ms: nil)
          return OrphanClose.new(closed: false) unless ACTIVE_STATUSES.include?(from_status)

          ::Registry::Run.transaction do
            row = ::Registry::Run.lock.find_by(run_id: run_id, status: from_status)
            next OrphanClose.new(closed: false) if row.nil?
            next OrphanClose.new(closed: false) if restarted?(row.attributes, from_status, quiet_since_ms)

            closed = RunRecord.from_hash(Rows.run(row.attributes).to_h.merge(
                                           "status" => outcome.status, "finished_at" => finished_at,
                                           "outcome" => outcome.to_h, "spend_usd_micros" => outcome.spend_usd_micros
                                         ))
            ::Registry::Run.where(run_id: run_id).update_all(Rows.run_row(closed))
            settled = settle_quota(run_id: run_id, actual_usd_micros: outcome.spend_usd_micros)
            OrphanClose.new(closed: true, settled: settled,
                            released: release_receipt(event_id: closed.trigger_id, run_id: run_id))
          end
        end

        sig { override.params(event_id: String, run_id: String, now_ms: Integer).returns(T::Boolean) }
        def consume_receipt(event_id:, run_id:, now_ms:) # rubocop:disable Naming/PredicateMethod
          ::Registry::TriggerReceipt.where(event_id: event_id, run_id: run_id)
                                    .update_all(consumed_at_ms: now_ms).positive?
        end

        # `SELECT ... FOR UPDATE` on the receipt: of two concurrent copies of the event, the
        # second waits, then sees the first one's lease and answers `busy`.
        sig do
          override.params(event_id: String, workflow_id: String, now_ms: Integer, window_ms: Integer,
                          lease_ms: Integer).returns(Redelivery)
        end
        def redeliver(event_id:, workflow_id:, now_ms:, window_ms:, lease_ms:)
          ::Registry::TriggerReceipt.transaction do
            receipt = ::Registry::TriggerReceipt.lock.find_by(event_id: event_id)&.attributes
            if receipt.nil? || receipt.fetch("claimed_at_ms") <= now_ms - window_ms
              next Redelivery.new(status: Redelivery::NONE)
            end

            owner = receipt.fetch("run_id")
            run_status, run_workflow_id = ::Registry::Run.where(run_id: owner).pick(:status, :workflow_id)
            status = Registry::Ledger.redelivery(
              consumed_at_ms: receipt.fetch("consumed_at_ms"), run_status: run_status, run_workflow_id: run_workflow_id,
              last_start_ms: [receipt.fetch("claimed_at_ms"), receipt.fetch("restarting_at_ms") || 0].max,
              workflow_id: workflow_id, now_ms: now_ms, lease_ms: lease_ms
            )
            if status == Redelivery::RESTART
              ::Registry::TriggerReceipt.where(event_id: event_id).update_all(restarting_at_ms: now_ms)
            end
            Redelivery.new(status: status, owner_run_id: owner)
          end
        end

        # Picks the batch by the `claimed_at_ms` index, then deletes it with the same filter
        # so a receipt re-claimed in between (a fresh `claimed_at_ms`) survives.
        sig { override.params(expired_at_ms: Integer, limit: Integer).returns(Integer) }
        def prune_receipts(expired_at_ms:, limit:)
          expired = ::Registry::TriggerReceipt.where(claimed_at_ms: ..expired_at_ms)
          ids = expired.order(:claimed_at_ms).limit(limit).pluck(:event_id)
          expired.where(event_id: ids).delete_all
        end

        sig { override.params(event_id: String, run_id: String).returns(T::Boolean) }
        def release_receipt(event_id:, run_id:) # rubocop:disable Naming/PredicateMethod
          ::Registry::TriggerReceipt.where(event_id: event_id, run_id: run_id).delete_all.positive?
        end

        sig { override.params(key: String).returns(T.nilable(CursorRecord)) }
        def get_cursor(key)
          row = ::Registry::Cursor.find_by(key: key)
          row.nil? ? nil : cursor_record(row.attributes)
        end

        sig { override.params(record: CursorRecord, expected_version: T.nilable(Integer)).returns(T::Boolean) }
        def put_cursor(record, expected_version:)
          ::Registry::Cursor.transaction do
            lock("cursor:#{record.key}")
            current = ::Registry::Cursor.find_by(key: record.key)
            next false unless current&.attributes&.fetch("version") == expected_version

            version = expected_version.nil? ? 0 : expected_version + 1
            row = Rows.row_from(record, []).merge("version" => version)
            ::Registry::Cursor.where(key: record.key).delete_all
            ::Registry::Cursor.create!(row)
            true
          end
        end

        sig { override.params(key: String, per_minute: Integer, now_ms: Integer).returns(T::Boolean) }
        def take_rate_token(key, per_minute:, now_ms:)
          ::Registry::RateLimit.transaction do
            ::Registry::RateLimit.insert({ "key" => key, "tokens" => per_minute, "remainder" => 0,
                                           "updated_at_ms" => now_ms }) # ON CONFLICT DO NOTHING
            row = ::Registry::RateLimit.lock.find_by!(key: key).attributes
            updated = row.fetch("updated_at_ms")
            allowed, tokens, remainder = TokenBucket.take(tokens: row.fetch("tokens"), per_minute: per_minute,
                                                          remainder: row.fetch("remainder"),
                                                          elapsed_ms: now_ms - updated)
            ::Registry::RateLimit.where(key: key).update_all(tokens: tokens, remainder: remainder,
                                                             updated_at_ms: [now_ms, updated].max)
            allowed
          end
        end

        private

        # Takes the row lock for `key`, creating the row first if this is its first use.
        sig { params(key: String).void }
        def lock(key)
          ::Registry::Counter.insert({ "key" => key, "value" => 0 }) # ON CONFLICT DO NOTHING
          ::Registry::Counter.lock.find_by!(key: key)
        end

        # Drops an expired receipt for the event, then `INSERT ... ON CONFLICT DO NOTHING` on
        # its primary key: the unique index, not the lock, decides between two claimants.
        # Nil when this run now holds the receipt; otherwise the run that does.
        sig { params(record: RunRecord, now_ms: Integer, window_ms: Integer).returns(T.nilable(String)) }
        def claim_receipt(record, now_ms, window_ms)
          receipts = ::Registry::TriggerReceipt
          receipts.where(event_id: record.trigger_id, claimed_at_ms: ..(now_ms - window_ms)).delete_all
          inserted = receipts.insert({ "event_id" => record.trigger_id, "team" => record.agent.team,
                                       "name" => record.agent.name, "run_id" => record.run_id,
                                       "claimed_at_ms" => now_ms }, returning: %w[event_id])
          return nil unless inserted.rows.empty?

          receipts.find_by!(event_id: record.trigger_id).attributes.fetch("run_id")
        end

        # Whether the receipt of the pending run `run` (its row's attributes) was leased or
        # consumed after `quiet_since_ms`; it is locked first.
        sig do
          params(run: T::Hash[String, T.untyped], from_status: String, quiet_since_ms: T.nilable(Integer))
            .returns(T::Boolean)
        end
        def restarted?(run, from_status, quiet_since_ms)
          return false unless from_status == Contracts::RunStatus::PENDING

          receipt = ::Registry::TriggerReceipt.lock.find_by(event_id: run.fetch("trigger_id"),
                                                            run_id: run.fetch("run_id"))&.attributes
          return false if receipt.nil?

          Registry::Ledger.started_since?(consumed_at_ms: receipt.fetch("consumed_at_ms"),
                                          restarting_at_ms: receipt.fetch("restarting_at_ms"),
                                          quiet_since_ms: quiet_since_ms)
        end

        sig { params(scope: T.untyped).returns(Integer) }
        def micros(scope)
          ActiveRecordStore.micros_sum(scope, :amount_usd_micros)
        end

        sig { params(run_id: String).returns(T::Boolean) }
        def entry_exists?(run_id)
          ::Registry::QuotaEntry.exists?(run_id: run_id)
        end

        sig { params(row: T::Hash[String, T.untyped]).returns(CursorRecord) }
        def cursor_record(row)
          CursorRecord.from_hash(row.slice("key", "value", "version", "last_fired_at", "updated_at"))
        end
      end
    end
  end
end
