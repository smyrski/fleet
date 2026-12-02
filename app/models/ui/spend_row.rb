# typed: strict
# frozen_string_literal: true

module Ui
  # One line of a spend table: today's and this month's ledger total in integer micro-USD
  # for a key ("team/name" for an agent, the team name, or "provider/model").
  class SpendRow < T::Struct
    extend T::Sig

    const :key, String
    const :today_micros, Integer
    const :month_micros, Integer

    # Rows for every key in either window, sorted by key.
    sig { params(today: T::Hash[String, Integer], month: T::Hash[String, Integer]).returns(T::Array[SpendRow]) }
    def self.merge(today, month)
      (today.keys | month.keys).sort.map do |key|
        new(key: key, today_micros: today.fetch(key, 0), month_micros: month.fetch(key, 0))
      end
    end

    # Agent rows ("team/name") rolled up to one row per team.
    sig { params(agents: T::Array[SpendRow]).returns(T::Array[SpendRow]) }
    def self.by_team(agents)
      agents.group_by(&:team).map do |team, rows|
        new(key: team, today_micros: rows.sum(0, &:today_micros), month_micros: rows.sum(0, &:month_micros))
      end
    end

    # A team's quota-ledger usage (settled plus reserved) as a row keyed by the team.
    sig { params(team: String, usage: Fleet::Registry::TeamUsage).returns(SpendRow) }
    def self.from_team_usage(team, usage)
      new(key: team, today_micros: usage.daily_usd_micros, month_micros: usage.monthly_usd_micros)
    end

    # `micros` as a whole percent of `cap`, rounded down by integer division; nil for a
    # zero cap.
    sig { params(micros: Integer, cap: Integer).returns(T.nilable(Integer)) }
    def self.percent(micros, cap)
      cap.positive? ? micros * 100 / cap : nil
    end

    sig { params(rows: T::Array[SpendRow], key: String).returns(SpendRow) }
    def self.total(rows, key: "Total")
      new(key: key, today_micros: rows.sum(0, &:today_micros), month_micros: rows.sum(0, &:month_micros))
    end

    # The part of an agent key before the "/".
    sig { returns(String) }
    def team
      key.split("/", 2).first.to_s
    end
  end
end
