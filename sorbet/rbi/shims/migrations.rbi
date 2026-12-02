# typed: true

# db/ is outside Sorbet's view; the migration with a unit spec is declared here so the spec
# can name it (spec/db/money_to_integer_micros_spec.rb).
class MoneyToIntegerMicros < ActiveRecord::Migration::Current
  sig { params(usd: T.untyped).returns(Integer) }
  def self.to_micros(usd); end

  sig { params(micros: T.untyped).returns(Float) }
  def self.to_usd(micros); end
end
