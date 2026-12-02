# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"

module Fleet
  module MCP
    class Prometheus
      # Which alerts, rules and targets a call lists. The API filters none of them by label,
      # so the service does, and a pinned `matcher` scope keeps only what carries it.
      module Select
        extend T::Sig

        Item = T.type_alias { T::Hash[String, T.untyped] }

        # Alerts in `state` ("all" for any) whose labels have every `exact` value and the scope.
        sig do
          params(alerts: T::Array[Item], state: String, exact: T::Hash[String, String], scope: T.nilable(Scope))
            .returns(T::Array[Item])
        end
        def self.alerts(alerts, state, exact, scope)
          alerts.select do |alert|
            found = alert["labels"].is_a?(Hash) ? alert["labels"] : {}
            next false unless state == "all" || alert["state"] == state

            exact.all? { |k, v| found[k] == v } && (scope.nil? || scope.match?(found))
          end
        end

        # `rule` of `group` as listed, or nil. In a scope, a rule is listed when its expression
        # carries the matcher or one of its alerts does, with only those alerts.
        sig do
          params(rule: Item, group: Item, type: T.nilable(String), name: T.nilable(String), scope: T.nilable(Scope))
            .returns(T.nilable(Item))
        end
        def self.rule(rule, group, type, name, scope)
          return nil unless type.nil? || rule["type"] == (type == "alert" ? "alerting" : "recording")

          needle = name.to_s.downcase
          return nil unless needle.empty? || [rule["name"], group["name"]].any? { |n| n.to_s.downcase.include?(needle) }
          return rule if scope.nil?

          alerts = Array(rule["alerts"]).select { |alert| alert.is_a?(Hash) && scope.match?(alert["labels"]) }
          scope.allows?(rule["query"].to_s) || !alerts.empty? ? rule.merge("alerts" => alerts) : nil
        end

        # Active targets of `pool` (a scrape pool or a job label) in the scope.
        sig { params(targets: T::Array[Item], pool: T.nilable(String), scope: T.nilable(Scope)).returns(T::Array[Item]) }
        def self.targets(targets, pool, scope)
          targets.select do |target|
            (pool.nil? || target["scrapePool"] == pool || target.dig("labels", "job") == pool) &&
              (scope.nil? || scope.match?(target["labels"]))
          end
        end

        # The targets to list one by one: those not up by default, or of `health` ("any": all).
        sig { params(targets: T::Array[Item], health: T.nilable(String)).returns(T::Array[Item]) }
        def self.listed(targets, health)
          targets.select do |target|
            health.nil? ? target["health"] != "up" : health == "any" || target["health"] == health
          end
        end

        # match[] selectors for series discovery: each checked against the scope, which stands
        # in for them when there are none (so label names and values stay inside it).
        sig { params(match: T::Array[String], scope: T.nilable(Scope)).returns(T::Array[String]) }
        def self.selectors(match, scope)
          selectors = match.map(&:strip).reject(&:empty?)
          return selectors if scope.nil?

          selectors.each { |selector| scope.check!(selector) }
          selectors.empty? ? [scope.selector] : selectors
        end
      end
    end
  end
end
