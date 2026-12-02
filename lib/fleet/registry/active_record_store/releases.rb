# typed: strict
# frozen_string_literal: true

require "json"
require "fleet/registry/releases"
require "fleet/registry/active_record_store/rows"

module Fleet
  module Registry
    class ActiveRecordStore < Store
      # Releases on the registry tables. Every state change runs in one transaction holding
      # the agent's `rollout:<team>/<name>` counter-row lock (the ledger's locking scheme),
      # so deploys, pins and decisions for one agent serialize on Postgres; the partial
      # unique index on `rollouts` backs the one-active-rollout rule. Admission never takes
      # the lock: it reads the active rollout row, whose two bundle hashes name the
      # versions directly, so a decision committing meanwhile cannot hand it a mix.
      class Releases < Registry::Releases
        extend T::Sig

        sig { params(store: ActiveRecordStore).void }
        def initialize(store:)
          super()
          @store = store
        end

        sig do
          override.params(record: AgentVersionRecord, spec: RolloutSpec, rollout_id: String, now: String)
                  .returns(T.nilable(RolloutRecord))
        end
        def deploy(record, spec:, rollout_id:, now:)
          agent = Contracts::AgentRef.new(team: record.team, name: record.name)
          locked(agent) do
            rollout = active_rollout(agent)
            active = @store.find_agent_version(agent)
            case Registry::Releases.deploy_action(record, spec, active&.bundle_hash, rollout)
            when :keep then rollout
            when :canary
              close(rollout, RolloutRecord::SUPERSEDED, "platform", "superseded by a new deploy", now)
              @store.register_agent_version(AgentVersionRecord.from_hash(record.to_h.merge("active" => false)))
              started = Registry::Releases.new_rollout(rollout_id, record, spec, T.must(active).bundle_hash, now)
              ::Registry::Rollout.create!(self.class.rollout_row(started))
              started
            else
              close(rollout, RolloutRecord::SUPERSEDED, "platform", "superseded by a new deploy", now)
              @store.register_agent_version(AgentVersionRecord.from_hash(record.to_h.merge("active" => true)))
              nil
            end
          end
        end

        sig { override.params(agent: Contracts::AgentRef).returns(T.nilable(RolloutRecord)) }
        def active_rollout(agent)
          row = ::Registry::Rollout.find_by(team: agent.team, name: agent.name, status: RolloutRecord::ACTIVE)
          row.nil? ? nil : self.class.rollout(row.attributes)
        end

        sig { override.returns(T::Array[RolloutRecord]) }
        def active_rollouts
          ::Registry::Rollout.where(status: RolloutRecord::ACTIVE).order(:started_at, :id)
                             .map { |row| self.class.rollout(row.attributes) }
        end

        sig { override.params(agent: Contracts::AgentRef).returns(T::Array[RolloutRecord]) }
        def rollouts(agent)
          ::Registry::Rollout.where(team: agent.team, name: agent.name).order(started_at: :desc, id: :desc)
                             .map { |row| self.class.rollout(row.attributes) }
        end

        sig do
          override.params(rollout_id: String, status: String, actor: String, reason: String, now: String)
                  .returns(T::Boolean)
        end
        def decide_rollout(rollout_id, status:, actor:, reason:, now:)
          row = ::Registry::Rollout.find_by(id: rollout_id)
          return false if row.nil?

          rollout = self.class.rollout(row.attributes)
          locked(rollout.agent) do
            next false unless close(rollout, status, actor, reason, now)

            promote!(rollout) if status == RolloutRecord::PROMOTED
            true
          end
        end

        sig do
          override.params(agent: Contracts::AgentRef, bundle_hash: String, actor: String, now: String)
                  .returns(T::Boolean)
        end
        def pin(agent, bundle_hash, actor:, now:)
          locked(agent) do
            version = @store.find_agent_version(agent, bundle_hash: bundle_hash)
            next false if version.nil?

            close(active_rollout(agent), RolloutRecord::SUPERSEDED, actor, "pinned #{bundle_hash}", now)
            activate(agent, bundle_hash)
            true
          end
        end

        sig do
          override.params(agent: Contracts::AgentRef, bundle_hash: String, since: String).returns(VersionStats)
        end
        def version_stats(agent, bundle_hash, since:)
          rows = ::Registry::Run.where(team: agent.team, name: agent.name, bundle_hash: bundle_hash)
                                .where(started_at: since..).where("root_run_id = run_id")
          runs = rows.map { |row| Rows.run(row.attributes) }
          approvals = ::Registry::Approval.where(run_id: runs.map(&:run_id))
                                          .map { |row| Rows.approval(row.attributes) }
          Registry::Releases.tally(bundle_hash, runs, approvals)
        end

        sig { override.params(record: EvalResultRecord).void }
        def record_eval_result(record)
          ::Registry::EvalResult.transaction do
            ::Registry::EvalResult.where(eval_id: record.eval_id, case_name: record.case_name).delete_all
            ::Registry::EvalResult.create!(self.class.eval_row(record))
          end
        end

        sig do
          override.params(agent: Contracts::AgentRef, bundle_hash: String).returns(T::Array[EvalResultRecord])
        end
        def eval_results(agent, bundle_hash:)
          ::Registry::EvalResult.where(team: agent.team, name: agent.name, bundle_hash: bundle_hash).order(:id)
                                .map { |row| self.class.eval_result(row.attributes) }
        end

        sig { override.params(event_id: String).returns(T.nilable(TriggerEventRecord)) }
        def trigger_event(event_id)
          row = ::Registry::TriggerEvent.find_by(event_id: event_id)
          row.nil? ? nil : Rows.trigger_event(row.attributes)
        end

        sig { override.params(run_id: String).returns(T::Array[CostRecord]) }
        def costs_for_run(run_id)
          ::Registry::Cost.where(run_id: run_id).order(:turn, :id).map do |row|
            attrs = row.attributes
            CostRecord.from_hash(attrs.except("id", "team", "name", "usage", "billed_period")
                                      .merge("agent" => { "team" => attrs["team"], "name" => attrs["name"] },
                                             "usage" => JSON.parse(attrs["usage"])))
          end
        end

        # ---- rows

        sig { params(record: RolloutRecord).returns(Rows::Row) }
        def self.rollout_row(record)
          Rows.row_from(record, %w[spec]).except("agent").merge("team" => record.agent.team,
                                                                "name" => record.agent.name)
        end

        sig { params(row: Rows::Row).returns(RolloutRecord) }
        def self.rollout(row)
          fields = row.slice("id", "stable_bundle_hash", "candidate_bundle_hash", "status", "started_at", "decided_at",
                             "actor", "reason")
          RolloutRecord.from_hash(fields.merge("agent" => { "team" => row["team"], "name" => row["name"] },
                                               "spec" => JSON.parse(row["spec"])))
        end

        sig { params(record: EvalResultRecord).returns(Rows::Row) }
        def self.eval_row(record)
          Rows.row_from(record, %w[baseline failures judge]).except("agent")
              .merge("team" => record.agent.team, "name" => record.agent.name)
        end

        sig { params(row: Rows::Row).returns(EvalResultRecord) }
        def self.eval_result(row)
          fields = row.except("id", "team", "name", "baseline", "failures", "judge")
          EvalResultRecord.from_hash(fields.merge("agent" => { "team" => row["team"], "name" => row["name"] },
                                                  "baseline" => JSON.parse(row["baseline"]),
                                                  "failures" => JSON.parse(row["failures"]),
                                                  "judge" => JSON.parse(row["judge"])))
        end

        private

        # Runs the block in a transaction holding the agent's rollout lock.
        sig do
          type_parameters(:R).params(agent: Contracts::AgentRef, blk: T.proc.returns(T.type_parameter(:R)))
                             .returns(T.type_parameter(:R))
        end
        def locked(agent, &blk)
          ::Registry::Rollout.transaction do
            key = "rollout:#{agent}"
            ::Registry::Counter.insert({ "key" => key, "value" => 0 }) # ON CONFLICT DO NOTHING
            ::Registry::Counter.lock.find_by!(key: key)
            blk.call
          end
        end

        # Closes the rollout if it is still active; true when this call closed it.
        sig do
          params(rollout: T.nilable(RolloutRecord), status: String, actor: String, reason: String, now: String)
            .returns(T::Boolean)
        end
        def close(rollout, status, actor, reason, now) # rubocop:disable Naming/PredicateMethod -- a write that reports whether it won
          return false if rollout.nil?

          ::Registry::Rollout.where(id: rollout.id, status: RolloutRecord::ACTIVE)
                             .update_all(status: status, actor: actor, reason: reason, decided_at: now) == 1
        end

        sig { params(rollout: RolloutRecord).void }
        def promote!(rollout)
          activate(rollout.agent, rollout.candidate_bundle_hash)
        end

        # Makes one registered version the agent's active one, in place.
        sig { params(agent: Contracts::AgentRef, bundle_hash: String).void }
        def activate(agent, bundle_hash)
          versions = ::Registry::AgentVersion.where(team: agent.team, name: agent.name)
          versions.where.not(bundle_hash: bundle_hash).update_all(active: false)
          versions.where(bundle_hash: bundle_hash).update_all(active: true)
        end
      end
    end
  end
end
