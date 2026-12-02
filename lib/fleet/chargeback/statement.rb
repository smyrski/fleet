# typed: strict
# frozen_string_literal: true

require "digest"
require "json"
require "sorbet-runtime"
require "fleet/chargeback/cost_centers"

module Fleet
  module Chargeback
    # One group of ledger rows (design §13 "Chargeback"): the spend billed to `team` for
    # runs rooted at its agent `agent`, made by the agent `spent_by` (`team/name`; another
    # agent when a subagent did the work) on one provider and model, from rows whose
    # `created_at` falls in `origin_period`. `calls` is the number of ledger rows.
    class Line < T::Struct
      extend T::Sig

      const :team, String
      const :agent, String
      const :spent_by, String
      const :provider, String
      const :model, String
      const :origin_period, String
      const :calls, Integer
      const :cost_usd_micros, Integer
      const :cost_center, T.nilable(String), default: nil

      # This line booked to its cost center.
      sig { params(cost_centers: CostCenters).returns(Line) }
      def booked(cost_centers)
        Line.new(team: team, agent: agent, spent_by: spent_by, provider: provider, model: model,
                 origin_period: origin_period, calls: calls, cost_usd_micros: cost_usd_micros,
                 cost_center: cost_centers.for(team, agent))
      end

      sig { returns(T::Array[String]) }
      def sort_key = [origin_period, cost_center.to_s, agent, spent_by, provider, model]
    end

    # One team's chargeback statement: a closed month's immutable snapshot (`closed`), the
    # running preview of a month not yet closed (`open`), or an arbitrary date range
    # (`range`). Every amount is an integer sum of the lines, which are integer sums of
    # ledger rows computed by the database, so a statement reconciles to the ledger exactly.
    # A line whose rows come from an earlier month than the statement's period is an
    # adjustment: ledger rows that arrived after their own month had closed.
    class Statement < T::Struct
      extend T::Sig

      FORMAT = "fleet.chargeback/v1"
      FORMAT_VERSION = 1
      STATUSES = %w[closed open range].freeze

      const :team, String
      const :status, String
      const :from, String
      const :to, String
      const :period, T.nilable(String), default: nil
      const :closed_at, T.nilable(String), default: nil
      const :closed_by, T.nilable(String), default: nil
      const :lines, T::Array[Line], default: []

      # The statements of `lines` (booked to cost centers), one per team, by team name.
      sig do
        params(lines: T::Array[Line], cost_centers: CostCenters, status: String, from: String, to: String,
               period: T.nilable(String), closed_at: T.nilable(String), closed_by: T.nilable(String))
          .returns(T::Array[Statement])
      end
      def self.build(lines, cost_centers:, status:, from:, to:, period: nil, closed_at: nil, closed_by: nil) # rubocop:disable Metrics/ParameterLists
        lines.map { |line| line.booked(cost_centers) }.group_by(&:team).sort.map do |team, mine|
          new(team: team, status: status, from: from, to: to, period: period, closed_at: closed_at,
              closed_by: closed_by, lines: mine.sort_by(&:sort_key))
        end
      end

      sig { returns(Integer) }
      def total_usd_micros = sum(lines)

      sig { returns(Integer) }
      def adjustments_usd_micros = sum(lines.select { |line| adjustment?(line) })

      sig { returns(Integer) }
      def unmapped_usd_micros = sum(lines.select { |line| line.cost_center.nil? })

      sig { returns(Integer) }
      def calls = lines.sum(0, &:calls)

      sig { params(line: Line).returns(T::Boolean) }
      def adjustment?(line) = !period.nil? && line.origin_period != period

      # What the push exporter sends as the Idempotency-Key: the same for every delivery of
      # this statement, and only of this one.
      sig { returns(String) }
      def idempotency_key = "fleet-chargeback-#{period || "#{from}..#{to}"}-#{team}-v#{FORMAT_VERSION}"

      # The statement as its JSON document. The key order is fixed, so the digest of a
      # closed statement's document never changes.
      sig { returns(T::Hash[String, T.untyped]) }
      def to_h
        { "format" => FORMAT, "idempotency_key" => idempotency_key, "status" => status, "team" => team,
          "period" => period, "from" => from, "to" => to, "closed_at" => closed_at, "closed_by" => closed_by,
          "currency" => "USD", "total_usd_micros" => total_usd_micros,
          "current_usd_micros" => total_usd_micros - adjustments_usd_micros,
          "adjustments_usd_micros" => adjustments_usd_micros, "unmapped_usd_micros" => unmapped_usd_micros,
          "calls" => calls, "lines" => lines.map { |line| line_h(line) }, **summaries }
      end

      sig { returns(String) }
      def to_json_document = JSON.generate(to_h)

      sig { returns(String) }
      def digest = "sha256:#{Digest::SHA256.hexdigest(to_json_document)}"

      # A statement from its JSON document (a stored closed statement).
      sig { params(document: T::Hash[String, T.untyped]).returns(Statement) }
      def self.from_h(document)
        team = document.fetch("team")
        lines = document.fetch("lines").map do |line|
          Line.new(team: team, agent: line.fetch("agent"), spent_by: line.fetch("spent_by"),
                   provider: line.fetch("provider"), model: line.fetch("model"),
                   origin_period: line.fetch("origin_period"), calls: line.fetch("calls"),
                   cost_usd_micros: line.fetch("cost_usd_micros"), cost_center: line["cost_center"])
        end
        new(team: team, status: document.fetch("status"), from: document.fetch("from"), to: document.fetch("to"),
            period: document["period"], closed_at: document["closed_at"], closed_by: document["closed_by"],
            lines: lines)
      end

      private

      sig { params(line: Line).returns(T::Hash[String, T.untyped]) }
      def line_h(line)
        { "cost_center" => line.cost_center, "agent" => line.agent, "spent_by" => line.spent_by,
          "provider" => line.provider, "model" => line.model, "origin_period" => line.origin_period,
          "adjustment" => adjustment?(line), "calls" => line.calls, "cost_usd_micros" => line.cost_usd_micros }
      end

      sig { returns(T::Hash[String, T::Array[T::Hash[String, T.untyped]]]) }
      def summaries
        { "by_cost_center" => rollup(%w[cost_center], ->(line) { [line.cost_center] }),
          "by_agent" => rollup(%w[agent], ->(line) { [line.agent] }),
          "by_model" => rollup(%w[provider model], ->(line) { [line.provider, line.model] }) }
      end

      # Integer sums of the lines grouped by `key`, its parts named by `names`.
      sig do
        params(names: T::Array[String], key: T.proc.params(line: Line).returns(T::Array[T.nilable(String)]))
          .returns(T::Array[T::Hash[String, T.untyped]])
      end
      def rollup(names, key)
        lines.group_by { |line| key.call(line) }.sort_by { |parts, _| parts.map(&:to_s) }.map do |parts, group|
          names.zip(parts).to_h.merge("calls" => group.sum(0, &:calls), "cost_usd_micros" => sum(group))
        end
      end

      sig { params(lines: T::Array[Line]).returns(Integer) }
      def sum(lines) = lines.sum(0, &:cost_usd_micros)
    end
  end
end
