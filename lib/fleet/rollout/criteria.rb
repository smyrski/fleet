# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/registry"

module Fleet
  module Rollout
    # The automatic canary decision (design §6: "compares cost and outcome metrics before
    # promotion"), a pure function of the spec, both versions' measures since the rollout
    # started, the time elapsed and the eval gate. All arithmetic is on integers: a rate
    # comparison `a/n > b/m + margin/100` is evaluated as `100·a·m > (100·b + margin·m)·n`.
    #
    # - Until the candidate has `min_runs` finished runs nothing is decided.
    # - Then it is rolled back, at once, when its failure rate or its denial rate (denied
    #   approvals per finished run) exceeds the stable version's by more than the margin,
    #   or its mean cost per finished run exceeds the stable mean by more than
    #   `max_cost_increase_pct` percent. With no finished stable runs the stable rates
    #   count as zero and cost is not compared.
    # - Otherwise it is promoted once `duration_seconds` have passed and, with
    #   `require_eval`, the candidate bundle's latest replay eval passed.
    module Criteria
      extend T::Sig

      HOLD = "hold"
      PROMOTE = "promote"
      ROLLBACK = "rollback"

      class Decision < T::Struct
        const :action, String
        const :reason, String
      end

      sig do
        params(spec: Registry::RolloutSpec, stable: Registry::VersionStats, candidate: Registry::VersionStats,
               elapsed_ms: Integer, eval_passed: T::Boolean).returns(Decision)
      end
      def self.decide(spec, stable, candidate, elapsed_ms:, eval_passed:)
        n = candidate.finished
        return hold("#{n} of #{spec.min_runs} canary runs finished") if n < spec.min_runs

        regression = regression(spec, stable, candidate)
        return Decision.new(action: ROLLBACK, reason: regression) if regression

        remaining_ms = (spec.duration_seconds * 1000) - elapsed_ms
        return hold("healthy; #{ceil_div(remaining_ms, 1000)}s of the canary period left") if remaining_ms.positive?
        return hold("healthy; waiting for a passing replay eval of the candidate") if spec.require_eval && !eval_passed

        Decision.new(action: PROMOTE, reason: "healthy after #{n} canary runs (#{summary(stable, candidate)})")
      end

      # The first measure on which the candidate does worse than allowed, as a sentence.
      sig do
        params(spec: Registry::RolloutSpec, stable: Registry::VersionStats, candidate: Registry::VersionStats)
          .returns(T.nilable(String))
      end
      def self.regression(spec, stable, candidate)
        rate_regression("failure", candidate.failed, stable.failed, stable, candidate,
                        spec.max_failure_rate_increase_pct) ||
          rate_regression("denial", candidate.denials, stable.denials, stable, candidate,
                          spec.max_denial_rate_increase_pct) ||
          cost_regression(spec, stable, candidate)
      end

      # A rate (`bad` of the candidate's finished runs against `base_bad` of the stable
      # version's) above the stable rate plus the margin, as a sentence.
      sig do
        params(label: String, bad: Integer, base_bad: Integer, stable: Registry::VersionStats,
               candidate: Registry::VersionStats, margin_pct: Integer).returns(T.nilable(String))
      end
      def self.rate_regression(label, bad, base_bad, stable, candidate, margin_pct) # rubocop:disable Metrics/ParameterLists
        return nil unless rate_exceeds?(bad, candidate.finished, base_bad, stable.finished, margin_pct)

        "#{label} rate #{pct(bad, candidate.finished)}% vs stable #{pct(base_bad, stable.finished)}% " \
          "(allowed +#{margin_pct} points)"
      end

      sig do
        params(spec: Registry::RolloutSpec, stable: Registry::VersionStats, candidate: Registry::VersionStats)
          .returns(T.nilable(String))
      end
      def self.cost_regression(spec, stable, candidate)
        return nil unless cost_exceeds?(stable, candidate, spec.max_cost_increase_pct)

        "mean cost #{mean(candidate)} vs stable #{mean(stable)} micro-USD per run " \
          "(allowed +#{spec.max_cost_increase_pct}%)"
      end

      # bad/total > base_bad/base_total + margin/100, the stable rate taken as 0 without
      # stable runs. `total` is positive.
      sig do
        params(bad: Integer, total: Integer, base_bad: Integer, base_total: Integer, margin_pct: Integer)
          .returns(T::Boolean)
      end
      def self.rate_exceeds?(bad, total, base_bad, base_total, margin_pct)
        return 100 * bad > margin_pct * total if base_total.zero?

        100 * bad * base_total > ((100 * base_bad) + (margin_pct * base_total)) * total
      end

      # mean(candidate) > mean(stable) · (100 + pct) / 100; skipped without stable runs.
      sig do
        params(stable: Registry::VersionStats, candidate: Registry::VersionStats, increase_pct: Integer)
          .returns(T::Boolean)
      end
      def self.cost_exceeds?(stable, candidate, increase_pct)
        return false if stable.finished.zero?

        100 * candidate.spend_usd_micros * stable.finished >
          (100 + increase_pct) * stable.spend_usd_micros * candidate.finished
      end

      sig { params(stable: Registry::VersionStats, candidate: Registry::VersionStats).returns(String) }
      def self.summary(stable, candidate)
        "failures #{candidate.failed}/#{candidate.finished} vs #{stable.failed}/#{stable.finished}, " \
          "mean cost #{mean(candidate)} vs #{mean(stable)} micro-USD"
      end

      sig { params(stats: Registry::VersionStats).returns(Integer) }
      def self.mean(stats)
        stats.finished.zero? ? 0 : stats.spend_usd_micros / stats.finished
      end

      sig { params(part: Integer, whole: Integer).returns(Integer) }
      def self.pct(part, whole)
        whole.zero? ? 0 : (100 * part) / whole
      end

      sig { params(a: Integer, b: Integer).returns(Integer) }
      def self.ceil_div(a, b)
        -(-a / b)
      end

      sig { params(reason: String).returns(Decision) }
      def self.hold(reason)
        Decision.new(action: HOLD, reason: reason)
      end
    end
  end
end
