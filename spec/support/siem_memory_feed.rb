# typed: false
# frozen_string_literal: true

require "fleet/siem"

# An in-memory Fleet::Siem::Feed for exporter specs: entries are appended by the spec, and
# `hold` makes a sink's claim look held by another exporter.
class SiemMemoryFeed
  include Fleet::Siem::Feed

  attr_reader :cursors

  def initialize
    @entries = []
    @cursors = {}
    @held = []
  end

  # Appends an event with the next id, or the given one to leave a gap; returns the id.
  def append(event, id: nil)
    assigned = id || ((@entries.last&.id || 0) + 1)
    @entries << Fleet::Siem::Entry.new(id: assigned, event: event)
    @entries.sort_by!(&:id)
    assigned
  end

  def hold(sink) = @held << sink

  def claim(sink, from_latest: false, &blk) # rubocop:disable Naming/PredicateMethod -- the Feed interface
    return false if @held.include?(sink)

    start = @cursors.fetch(sink) { from_latest ? @entries.last&.id.to_i : 0 }
    @cursors[sink] = blk.call(start)
    true
  end

  def entries_after(last_id, limit) = @entries.select { |e| e.id > last_id }.first(limit)
end
