# typed: strict
# frozen_string_literal: true

module Registry
  # Read-only listings for the web UI on top of a `Fleet::Registry::Store`. This base
  # implementation uses only the Store interface, so it works with the in-memory registry
  # (local runs, tests); `RelationalQueries` overrides the listings with SQL when the store
  # is ActiveRecord-backed. Everything here is a view over registry rows; nothing writes.
  #
  # Money is integer micro-USD throughout, exactly as the ledger stores it (`cost_usd_micros`);
  # every sum is integer arithmetic. `teams` arguments scope a listing to the teams a UI
  # user may see (nil: every team).
  class Queries
    extend T::Sig

    ACTIVE_STATUSES = %w[pending running waiting_human waiting_approval].freeze
    DEFAULT_LIMIT = 100

    Teams = T.type_alias { T.nilable(T::Array[String]) }

    sig { params(store: Fleet::Registry::Store).returns(Queries) }
    def self.for(store)
      store.is_a?(Fleet::Registry::ActiveRecordStore) ? RelationalQueries.new(store) : new(store)
    end

    sig { returns(String) }
    def self.today_start
      Time.current.beginning_of_day.iso8601
    end

    sig { returns(String) }
    def self.month_start
      Time.current.beginning_of_month.iso8601
    end

    sig { params(store: Fleet::Registry::Store).void }
    def initialize(store)
      @store = store
    end

    sig { returns(Fleet::Registry::Store) }
    attr_reader :store

    # ---- pass-through reads

    sig { params(run_id: String).returns(T.nilable(Fleet::Registry::RunRecord)) }
    def run(run_id)
      @store.get_run(run_id)
    end

    sig { params(run_id: String).returns(T::Array[Fleet::Registry::MessageRecord]) }
    def messages(run_id)
      @store.messages(run_id)
    end

    sig { params(run_id: String).returns(T::Array[Fleet::Registry::AuditEvent]) }
    def audit(run_id)
      @store.audit_for_run(run_id)
    end

    sig { params(request_id: String).returns(T.nilable(Fleet::Registry::ApprovalRecord)) }
    def approval(request_id)
      @store.find_approval(request_id)
    end

    sig { params(ref: String).returns(T.nilable(String)) }
    def blob(ref)
      @store.get_blob(ref)
    end

    sig { params(teams: Teams).returns(T::Array[Fleet::Registry::AgentVersionRecord]) }
    def active_agents(teams: nil)
      @store.active_agent_versions.select { |v| teams.nil? || teams.include?(v.team) }
    end

    sig { params(agent: Fleet::Contracts::AgentRef).returns(T.nilable(Fleet::Registry::AgentVersionRecord)) }
    def active_agent(agent)
      @store.find_agent_version(agent)
    end

    sig { params(agent: Fleet::Contracts::AgentRef, since: String).returns(Integer) }
    def spend_for_agent(agent, since:)
      @store.spend_for_agent(agent, since: since)
    end

    # The run's ledger total including its subagents' rows, at any depth.
    sig { params(run_id: String).returns(Integer) }
    def spend_for_run(run_id)
      @store.spend_for_run(run_id)
    end

    # The run's subagents, oldest first.
    sig { params(run_id: String).returns(T::Array[Fleet::Registry::RunRecord]) }
    def child_runs(run_id)
      @store.child_runs(run_id)
    end

    # Active canary rollouts keyed by "team/name" (one query for every agent).
    sig { params(teams: Teams).returns(T::Hash[String, Fleet::Registry::RolloutRecord]) }
    def active_rollouts(teams: nil)
      rollouts = @store.releases.active_rollouts.select { |r| teams.nil? || teams.include?(r.agent.team) }
      rollouts.index_by { |r| r.agent.to_s }
    end

    # Every rollout of the agent, newest first.
    sig { params(agent: Fleet::Contracts::AgentRef).returns(T::Array[Fleet::Registry::RolloutRecord]) }
    def rollouts(agent)
      @store.releases.rollouts(agent)
    end

    # ---- listings (overridden with SQL in RelationalQueries)

    # Runs newest first, optionally filtered. Without a relational store only runs of
    # agents with an active version are visible.
    sig do
      params(team: T.nilable(String), agent: T.nilable(String), status: T.nilable(String), teams: Teams,
             limit: Integer).returns(T::Array[Fleet::Registry::RunRecord])
    end
    def runs(team: nil, agent: nil, status: nil, teams: nil, limit: DEFAULT_LIMIT)
      selected = all_runs(teams).select do |r|
        (team.nil? || r.agent.team == team) && (agent.nil? || r.agent.name == agent) &&
          (status.nil? || r.status == status)
      end
      newest_first(selected).first(limit)
    end

    sig { params(agent: Fleet::Contracts::AgentRef, limit: Integer).returns(T::Array[Fleet::Registry::RunRecord]) }
    def runs_for_agent(agent, limit: DEFAULT_LIMIT)
      newest_first(@store.runs_for_agent(agent)).first(limit)
    end

    sig { params(teams: Teams).returns(Integer) }
    def active_run_count(teams: nil)
      all_runs(teams).count { |r| ACTIVE_STATUSES.include?(r.status) }
    end

    # Agents offered as run filters: every agent with an active version or a run.
    sig { params(teams: Teams).returns(T::Array[Fleet::Contracts::AgentRef]) }
    def known_agents(teams: nil)
      refs = active_agents(teams: teams).map { |v| Fleet::Contracts::AgentRef.new(team: v.team, name: v.name) }
      refs.uniq(&:to_s).sort_by(&:to_s)
    end

    # Each agent's newest run (any status, subagent runs included) keyed by "team/name".
    sig { params(teams: Teams).returns(T::Hash[String, Fleet::Registry::RunRecord]) }
    def last_runs(teams: nil)
      known_agents(teams: teams).each_with_object({}) do |ref, last|
        run = runs_for_agent(ref, limit: 1).first
        last[ref.to_s] = run if run
      end
    end

    # The agent's registered versions, newest first. The Store interface finds only the
    # active one; the relational registry lists every version it ever registered.
    sig do
      params(agent: Fleet::Contracts::AgentRef, limit: Integer).returns(T::Array[Fleet::Registry::AgentVersionRecord])
    end
    def agent_versions(agent, limit: DEFAULT_LIMIT)
      [@store.find_agent_version(agent)].compact.first(limit)
    end

    # The cost ledger has no per-run listing in the Store interface, so the fallback shows
    # only the run total.
    sig { params(_run_id: String).returns(T::Array[Fleet::Registry::CostRecord]) }
    def costs_for_run(_run_id)
      []
    end

    sig { params(_run_id: String).returns(T::Array[Fleet::Registry::ToolCallRecord]) }
    def tool_calls_for_run(_run_id)
      []
    end

    # Every approval request the run raised, decided or not, in request order. Found
    # through the run's `approval.requested` audit events.
    sig { params(run_id: String).returns(T::Array[Fleet::Registry::ApprovalRecord]) }
    def approvals_for_run(run_id)
      ids = audit(run_id).select { |e| e.kind == "approval.requested" }.map { |e| e.detail["request_id"].to_s }
      ids.uniq.filter_map { |id| approval(id) }
    end

    # Approval requests without a decision, oldest first.
    sig { params(teams: Teams).returns(T::Array[Fleet::Registry::ApprovalRecord]) }
    def pending_approvals(teams: nil)
      records = all_runs(teams).flat_map { |run| approvals_for_run(run.run_id) }
      records.select { |a| a.decision.nil? }.sort_by(&:created_at)
    end

    # Spend since `since` in micro-USD keyed by "team/name". The fallback covers agents
    # with an active version.
    sig { params(since: String, teams: Teams).returns(T::Hash[String, Integer]) }
    def spend_by_agent(since:, teams: nil)
      known_agents(teams: teams).to_h { |ref| [ref.to_s, spend_for_agent(ref, since: since)] }
    end

    # What the team's agents used together (settled spend plus open reservations) in the
    # current UTC day and month: the quota ledger's figure the team caps compare against.
    sig { params(team: String).returns(Fleet::Registry::TeamUsage) }
    def team_quota_usage(team)
      @store.team_quota_usage(team: team, now: Time.current.utc.iso8601)
    end

    # The team's most recent refused triggers (quota, `max_parallel`), newest first. The
    # Store interface has no trigger-event listing, so only the relational registry has them.
    sig { params(team: String, limit: Integer).returns(T::Array[Fleet::Registry::TriggerEventRecord]) }
    def refused_triggers(team:, limit: DEFAULT_LIMIT)
      []
    end

    # Spend since `since` in micro-USD keyed by "provider/model" for one team. The Store
    # interface has no ledger listing, so only the relational registry can break it down.
    sig { params(team: String, since: String).returns(T::Hash[String, Integer]) }
    def spend_by_model(team:, since:)
      {}
    end

    private

    sig { params(teams: Teams).returns(T::Array[Fleet::Registry::RunRecord]) }
    def all_runs(teams)
      known_agents(teams: teams).flat_map { |ref| @store.runs_for_agent(ref) }
    end

    sig { params(runs: T::Array[Fleet::Registry::RunRecord]).returns(T::Array[Fleet::Registry::RunRecord]) }
    def newest_first(runs)
      runs.sort_by { |r| [r.started_at, r.run_id] }.reverse
    end
  end
end
