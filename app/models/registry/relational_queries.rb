# typed: strict
# frozen_string_literal: true

module Registry
  # `Queries` over the ActiveRecord registry: the listings the Store interface lacks (runs
  # across agents, open approvals, the per-run ledger, spend grouped by agent or model)
  # become plain queries on the registry tables. Rows are converted with the store's own
  # `Rows` module so the UI sees the same records the workflow writes. Ledger amounts are
  # bigint micro-USD summed by the database (`SUM`, grouped where needed), so totals are
  # exact and agree with the per-row amounts on screen.
  class RelationalQueries < Queries
    extend T::Sig

    Rows = Fleet::Registry::ActiveRecordStore::Rows

    sig do
      override
        .params(team: T.nilable(String), agent: T.nilable(String), status: T.nilable(String), teams: Teams,
                limit: Integer).returns(T::Array[Fleet::Registry::RunRecord])
    end
    def runs(team: nil, agent: nil, status: nil, teams: nil, limit: DEFAULT_LIMIT)
      scope = visible(Run.all, teams)
      scope = scope.where(team: team) if team
      scope = scope.where(name: agent) if agent
      scope = scope.where(status: status) if status
      scope.order(started_at: :desc, run_id: :desc).limit(limit).map { |row| Rows.run(row.attributes) }
    end

    sig do
      override.params(agent: Fleet::Contracts::AgentRef, limit: Integer).returns(T::Array[Fleet::Registry::RunRecord])
    end
    def runs_for_agent(agent, limit: DEFAULT_LIMIT)
      runs(team: agent.team, agent: agent.name, limit: limit)
    end

    sig { override.params(teams: Teams).returns(Integer) }
    def active_run_count(teams: nil)
      visible(Run.where(status: ACTIVE_STATUSES), teams).count
    end

    sig { override.params(teams: Teams).returns(T::Array[Fleet::Contracts::AgentRef]) }
    def known_agents(teams: nil)
      seen = visible(Run.distinct, teams).pluck(:team, :name).map do |team, name|
        Fleet::Contracts::AgentRef.new(team: team, name: name)
      end
      (super + seen).uniq(&:to_s).sort_by(&:to_s)
    end

    # One query: each active agent's newest run, picked by a correlated `LIMIT 1` that reads
    # the (team, name, started_at, run_id) index backwards, so its cost follows the number
    # of agents, not of runs.
    sig { override.params(teams: Teams).returns(T::Hash[String, Fleet::Registry::RunRecord]) }
    def last_runs(teams: nil)
      newest = Run.select(:run_id).where("runs.team = agent_versions.team AND runs.name = agent_versions.name")
                  .order(started_at: :desc, run_id: :desc).limit(1)
      ids = visible(AgentVersion.where(active: true), teams).select(Arel.sql("(#{newest.to_sql})"))
      Run.where(run_id: ids).to_h { |row| ["#{row.team}/#{row.name}", Rows.run(row.attributes)] }
    end

    sig do
      override.params(agent: Fleet::Contracts::AgentRef, limit: Integer)
              .returns(T::Array[Fleet::Registry::AgentVersionRecord])
    end
    def agent_versions(agent, limit: DEFAULT_LIMIT)
      AgentVersion.where(team: agent.team, name: agent.name).order(id: :desc).limit(limit)
                  .map { |row| Rows.agent_version(row.attributes) }
    end

    sig { override.params(run_id: String).returns(Integer) }
    def spend_for_run(run_id)
      Fleet::Registry::ActiveRecordStore::Lineage.subtree_spend(run_id)
    end

    sig { override.params(run_id: String).returns(T::Array[Fleet::Registry::RunRecord]) }
    def child_runs(run_id)
      Fleet::Registry::ActiveRecordStore::Lineage.children(run_id)
    end

    sig { override.params(agent: Fleet::Contracts::AgentRef, since: String).returns(Integer) }
    def spend_for_agent(agent, since:)
      micros_sum(Cost.where(team: agent.team, name: agent.name, created_at: since..))
    end

    sig { override.params(run_id: String).returns(T::Array[Fleet::Registry::CostRecord]) }
    def costs_for_run(run_id)
      Cost.where(run_id: run_id).order(:turn, :id).map { |row| cost(row.attributes) }
    end

    sig { override.params(run_id: String).returns(T::Array[Fleet::Registry::ToolCallRecord]) }
    def tool_calls_for_run(run_id)
      ToolCall.where(run_id: run_id).order(:turn, :created_at).map { |row| Rows.tool_call(row.attributes) }
    end

    sig { override.params(run_id: String).returns(T::Array[Fleet::Registry::ApprovalRecord]) }
    def approvals_for_run(run_id)
      Approval.where(run_id: run_id).order(:created_at, :request_id).map { |row| Rows.approval(row.attributes) }
    end

    sig { override.params(teams: Teams).returns(T::Array[Fleet::Registry::ApprovalRecord]) }
    def pending_approvals(teams: nil)
      scope = Approval.where(decision: nil)
      scope = scope.where(run_id: Run.where(team: teams).select(:run_id)) if teams
      scope.order(:created_at, :request_id).map { |row| Rows.approval(row.attributes) }
    end

    sig { override.params(since: String, teams: Teams).returns(T::Hash[String, Integer]) }
    def spend_by_agent(since:, teams: nil)
      sums = visible(Cost.where(created_at: since..), teams).group(:team, :name).sum(:cost_usd_micros)
      sums.to_h { |(team, name), micros| ["#{team}/#{name}", Integer(micros)] }.sort.to_h
    end

    sig { override.params(team: String, since: String).returns(T::Hash[String, Integer]) }
    def spend_by_model(team:, since:)
      sums = Cost.where(team: team, created_at: since..).group(:provider, :model).sum(:cost_usd_micros)
      sums.to_h { |(provider, model), micros| ["#{provider}/#{model}", Integer(micros)] }.sort.to_h
    end

    sig do
      override.params(team: String, limit: Integer).returns(T::Array[Fleet::Registry::TriggerEventRecord])
    end
    def refused_triggers(team:, limit: DEFAULT_LIMIT)
      TriggerEvent.where(team: team, accepted: false).order(received_at: :desc, event_id: :desc).limit(limit)
                  .map { |row| Rows.trigger_event(row.attributes) }
    end

    private

    sig { params(scope: T.untyped, teams: Teams).returns(T.untyped) }
    def visible(scope, teams)
      teams.nil? ? scope : scope.where(team: teams)
    end

    sig { params(scope: T.untyped).returns(Integer) }
    def micros_sum(scope)
      Fleet::Registry::ActiveRecordStore.micros_sum(scope, :cost_usd_micros)
    end

    sig { params(row: T::Hash[String, T.untyped]).returns(Fleet::Registry::CostRecord) }
    def cost(row)
      fields = row.slice("run_id", "turn", "root_run_id", "provider", "model", "cost_usd_micros", "latency_ms",
                         "trigger_source", "created_at")
      Fleet::Registry::CostRecord.from_hash(fields.merge("agent" => { "team" => row["team"], "name" => row["name"] },
                                                         "usage" => JSON.parse(row["usage"])))
    end
  end
end
