# typed: strict
# frozen_string_literal: true

module Ui
  # The agent catalog (design §17): every active agent version the user may see, with its
  # active canary, newest run, and recent ledger spend, filtered by the index page's search
  # form. Loading takes a fixed number of queries however many agents there are: the
  # active versions, the active rollouts, the newest run per agent (one windowed query),
  # and the spend per agent (one grouped sum). Filtering is in memory over the versions,
  # whose plans are loaded anyway.
  module Catalog
    extend T::Sig

    # The window of the index's spend column.
    SPEND_DAYS = 30

    # One agent in the catalog. `spend_usd_micros` is its ledger total over SPEND_DAYS.
    class Entry < T::Struct
      extend T::Sig

      const :version, Fleet::Registry::AgentVersionRecord
      const :rollout, T.nilable(Fleet::Registry::RolloutRecord)
      const :last_run, T.nilable(Fleet::Registry::RunRecord)
      const :spend_usd_micros, Integer

      sig { returns(String) }
      def team
        version.team
      end

      sig { returns(String) }
      def name
        version.name
      end

      sig { returns(T::Array[String]) }
      def trigger_types
        version.triggers.map { |t| t["type"].to_s }.uniq
      end

      # The tools and servers a person would search for: MCP servers and every tool that is
      # not a platform built-in (every agent has those).
      sig { returns(T::Array[String]) }
      def tool_names
        servers = version.plan.mcp_servers.map(&:name)
        (servers + version.plan.tools.reject { |t| t.source == "builtin" }.map(&:name)).uniq
      end

      # Everything the free-text search looks in, lower-cased.
      sig { returns(String) }
      def haystack
        plan = version.plan
        [team, name, "#{team}/#{name}", plan.description, *plan.owners, *trigger_types, *tool_names,
         plan.model.primary, *plan.model.fallbacks].join("\n").downcase
      end
    end

    # The index page's search form: free text (every term must match), and exact team,
    # trigger type, and tool or server filters. Blank fields do not filter.
    class Filter < T::Struct
      extend T::Sig

      const :query, T.nilable(String), default: nil
      const :team, T.nilable(String), default: nil
      const :trigger, T.nilable(String), default: nil
      const :tool, T.nilable(String), default: nil

      sig { returns(T::Boolean) }
      def any?
        [query, team, trigger, tool].any?
      end

      sig { params(entry: Entry).returns(T::Boolean) }
      def matches?(entry)
        (team.nil? || entry.team == team) &&
          (trigger.nil? || entry.trigger_types.include?(trigger)) &&
          (tool.nil? || entry.tool_names.include?(tool)) && text_match?(entry)
      end

      private

      sig { params(entry: Entry).returns(T::Boolean) }
      def text_match?(entry)
        haystack = entry.haystack
        query.to_s.downcase.split.all? { |term| haystack.include?(term) }
      end
    end

    # The choices the filter form offers, from every visible entry (not just the matches).
    class Facets < T::Struct
      const :teams, T::Array[String]
      const :triggers, T::Array[String]
      const :tools, T::Array[String]
    end

    # Every visible entry, sorted by team and name.
    sig do
      params(queries: ::Registry::Queries, teams: T.nilable(T::Array[String])).returns(T::Array[Entry])
    end
    def self.load(queries, teams:)
      versions = queries.active_agents(teams: teams).sort_by { |v| [v.team, v.name] }
      rollouts = queries.active_rollouts(teams: teams)
      last_runs = queries.last_runs(teams: teams)
      spend = queries.spend_by_agent(since: spend_since, teams: teams)
      versions.map do |v|
        key = "#{v.team}/#{v.name}"
        Entry.new(version: v, rollout: rollouts[key], last_run: last_runs[key], spend_usd_micros: spend.fetch(key, 0))
      end
    end

    # The start of the spend window: midnight SPEND_DAYS days before today.
    sig { returns(String) }
    def self.spend_since
      (Time.current.beginning_of_day - SPEND_DAYS.days).iso8601
    end

    sig { params(entries: T::Array[Entry]).returns(Facets) }
    def self.facets(entries)
      Facets.new(teams: entries.map(&:team).uniq.sort, triggers: entries.flat_map(&:trigger_types).uniq.sort,
                 tools: entries.flat_map(&:tool_names).uniq.sort)
    end
  end
end
