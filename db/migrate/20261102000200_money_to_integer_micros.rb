# typed: false
# frozen_string_literal: true

# Money becomes integer micro-USD (1 USD = 1_000_000 micros) everywhere it is stored
# (design §13): the three float columns become bigint `*_usd_micros` columns, and the
# money fields inside the JSON contract columns are renamed and converted the same way.
#
# Conversion policy (applied once per stored value, never to a sum): the stored double is
# read through its shortest round-trip decimal text (Ruby's Float#to_s, the text the
# application wrote it from), that decimal is multiplied by 1_000_000 as a Rational, and
# the result is rounded half up (away from zero) to an integer. Every amount the
# application ever wrote was a whole number of micros divided by 1_000_000, so this
# recovers those micros exactly; a float that drifted (a Float sum such as
# 0.30000000000000004) lands on the nearest micro. Nothing passes through Float
# multiplication.
#
#   costs.cost_usd          float -> costs.cost_usd_micros          bigint NOT NULL
#   runs.spend_usd          float -> runs.spend_usd_micros          bigint NOT NULL DEFAULT 0
#   quota_entries.amount_usd float -> quota_entries.amount_usd_micros bigint NOT NULL
#   agent_versions.plan     budget.max_usd -> budget.max_usd_micros,
#                           quotas.daily_usd / monthly_usd -> quotas.*_usd_micros
#   runs.outcome            spend_usd -> spend_usd_micros
#
# `audit_events.detail` is an append-only record of what happened and keeps the keys it
# was written with. `down` restores the float columns (micros / 1_000_000 as the nearest
# double) and the old JSON keys.
class MoneyToIntegerMicros < ActiveRecord::Migration[8.1]
  MICROS_PER_USD = 1_000_000

  # table, old float column, new bigint column, default
  COLUMNS = [
    %i[costs cost_usd cost_usd_micros],
    [:runs, :spend_usd, :spend_usd_micros, 0],
    %i[quota_entries amount_usd amount_usd_micros]
  ].freeze

  # Paths of money fields inside JSON columns: [table, key column, json column, [[path..., old, new]]].
  JSON_FIELDS = [
    [:agent_versions, :id, :plan, [%w[budget max_usd max_usd_micros], %w[quotas daily_usd daily_usd_micros],
                                   %w[quotas monthly_usd monthly_usd_micros]]],
    [:runs, :run_id, :outcome, [%w[spend_usd spend_usd_micros]]]
  ].freeze

  # Stored USD (Float, Integer, or decimal text) as micros, rounded half up once.
  def self.to_micros(usd)
    (Rational(usd.to_s) * MICROS_PER_USD).round(half: :up)
  end

  # Micros as the nearest double, for `down` only.
  def self.to_usd(micros)
    Rational(Integer(micros), MICROS_PER_USD).to_f
  end

  def up
    COLUMNS.each do |table, old, new, default|
      add_column table, new, :bigint
      convert_column(table, old, new) { |usd| self.class.to_micros(usd) }
      change_column_default table, new, default unless default.nil?
      change_column_null table, new, false
      remove_column table, old
    end
    JSON_FIELDS.each { |table, key, column, fields| convert_json(table, key, column, fields, :up) }
  end

  def down
    COLUMNS.each do |table, old, new, default|
      add_column table, old, :float
      convert_column(table, new, old) { |micros| self.class.to_usd(micros) }
      change_column_default table, old, self.class.to_usd(default) unless default.nil?
      change_column_null table, old, false
      remove_column table, new
    end
    JSON_FIELDS.each { |table, key, column, fields| convert_json(table, key, column, fields, :down) }
  end

  private

  # One UPDATE per distinct stored value, so the conversion runs once per value.
  def convert_column(table, from, to)
    t = quote_table_name(table)
    connection.select_values("SELECT DISTINCT #{quote_column_name(from)} FROM #{t}").each do |value|
      next if value.nil?

      converted = yield(value)
      connection.execute("UPDATE #{t} SET #{quote_column_name(to)} = #{connection.quote(converted)} " \
                         "WHERE #{quote_column_name(from)} = #{connection.quote(value)}")
    end
  end

  def convert_json(table, key, column, fields, direction)
    t = quote_table_name(table)
    rows = connection.select_rows("SELECT #{quote_column_name(key)}, #{quote_column_name(column)} FROM #{t} " \
                                  "WHERE #{quote_column_name(column)} IS NOT NULL")
    rows.each do |id, text|
      data = JSON.parse(text)
      next unless fields.map { |path| renamed?(data, path, direction) }.any?

      connection.execute("UPDATE #{t} SET #{quote_column_name(column)} = #{connection.quote(JSON.generate(data))} " \
                         "WHERE #{quote_column_name(key)} = #{connection.quote(id)}")
    end
  end

  # Renames and converts one field in place; true when it was present.
  def renamed?(data, path, direction)
    *parents, old, new = path
    from, to = direction == :up ? [old, new] : [new, old]
    holder = parents.reduce(data) { |h, k| h.is_a?(Hash) ? h[k] : nil }
    return false unless holder.is_a?(Hash) && holder.key?(from)

    value = holder.delete(from)
    holder[to] = if value.nil?
                   nil
                 else
                   direction == :up ? self.class.to_micros(value) : self.class.to_usd(value)
                 end
    true
  end

  def quote_table_name(name)
    connection.quote_table_name(name)
  end

  def quote_column_name(name)
    connection.quote_column_name(name)
  end
end
