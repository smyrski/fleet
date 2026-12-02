# typed: false
# frozen_string_literal: true

require "fleet/chargeback"

# An in-memory Fleet::Chargeback::Feed for exporter specs: statements are appended by the
# spec, `hold` makes a destination's claim look held by another exporter, and a claim whose
# block raises leaves the cursor and the exports where they were.
class ChargebackMemoryFeed
  include Fleet::Chargeback::Feed

  attr_reader :cursors, :exports

  def initialize
    @entries = []
    @cursors = {}
    @exports = []
    @held = []
  end

  def self.statement(team, period: "2026-10")
    line = Fleet::Chargeback::Line.new(team: team, agent: "a", spent_by: "#{team}/a", provider: "anthropic",
                                       model: "m", origin_period: period, calls: 1, cost_usd_micros: 42)
    Fleet::Chargeback::Statement.new(team: team, status: "closed", from: "#{period}-01T00:00:00Z",
                                     to: "2026-11-01T00:00:00Z", period: period, lines: [line])
  end

  def append(team)
    statement = self.class.statement(team)
    id = @entries.size + 1
    @entries << Fleet::Chargeback::Entry.new(id: id, digest: statement.digest, statement: statement)
    id
  end

  def hold(destination) = @held << destination

  def claim(destination, &blk) # rubocop:disable Naming/PredicateMethod -- the Feed interface
    return false if @held.include?(destination)

    exports = @exports.dup
    begin
      @cursors[destination] = blk.call(@cursors.fetch(destination, 0))
    rescue StandardError
      @exports = exports
      raise
    end
    true
  end

  def statement_after(last_id) = @entries.find { |e| e.id > last_id }

  def exported(entry, destination) = @exports << [entry.id, destination]
end
