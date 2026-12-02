# typed: strict
# frozen_string_literal: true

module Ui
  # The agent catalog (design §17). GET /ui/agents lists every active agent the user may see,
  # grouped by team, with search and filters (Ui::Catalog). GET /ui/agents/:team/:name is
  # what one agent does and may do, read from its active plan: description, owners,
  # instructions, triggers (secrets redacted), tools and servers, credentials by name and
  # engine, OpenAPPA mode, budgets and quotas, models, subagents; plus its version history,
  # rollouts and an active canary with its Promote and Roll back buttons, spend, and recent
  # runs. Both are scoped to the user's teams like the run pages.
  class AgentsController < BaseController
    extend T::Sig

    RECENT_RUNS = 50
    VERSIONS = 20
    ROLLOUTS = 20

    sig { void }
    def index
      entries = Catalog.load(queries, teams: teams)
      search = Catalog::Filter.new(query: filter(:q), team: filter(:team), trigger: filter(:trigger),
                                   tool: filter(:tool))
      render :index, locals: { entries: entries.select { |e| search.matches?(e) }, total: entries.size,
                               search: search, facets: Catalog.facets(entries), spend_days: Catalog::SPEND_DAYS }
    end

    sig { void }
    def show
      ref = Fleet::Contracts::AgentRef.new(team: params[:team].to_s, name: params[:name].to_s)
      authorize_team!(ref.team)
      version = queries.active_agent(ref) or raise NotFound, "no active version of agent #{ref}"
      render :show, locals: {
        version: version, runs: queries.runs_for_agent(ref, limit: RECENT_RUNS), rollout: rollout_status(ref),
        versions: queries.agent_versions(ref, limit: VERSIONS), rollouts: queries.rollouts(ref).first(ROLLOUTS),
        models: model_routes(version.plan.model), **spend(ref)
      }
    end

    private

    sig { params(ref: Fleet::Contracts::AgentRef).returns(T::Hash[Symbol, Integer]) }
    def spend(ref)
      { spend_today: queries.spend_for_agent(ref, since: ::Registry::Queries.today_start),
        spend_month: queries.spend_for_agent(ref, since: ::Registry::Queries.month_start) }
    end

    # The agent's active canary with both arms' measures, or nil (design §6).
    sig { params(ref: Fleet::Contracts::AgentRef).returns(T.nilable(Fleet::Rollout::Manager::Status)) }
    def rollout_status(ref)
      rollout = Runtime.store.releases.active_rollout(ref)
      rollout && Fleet::Rollout::Manager.new(store: Runtime.store).status(rollout)
    end

    # Each model name the plan routes to (primary, then fallbacks) with the `provider/model`
    # entries the platform model config expands it to (design §11.2). Without a readable
    # model config the page shows the names as written.
    sig { params(model: Fleet::Contracts::ModelSpec).returns(T::Hash[String, T::Array[String]]) }
    def model_routes(model)
      config = Fleet::ModelConfig.default
      [model.primary, *model.fallbacks].index_with { |name| config.expand(name) }
    rescue Fleet::ModelConfig::Error
      {}
    end
  end
end
