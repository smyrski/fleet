# typed: false
# frozen_string_literal: true

require "fleet/control/queue_source"

# Queue sources for the queue consumer specs (Fleet::Control::QueueSource).
module FakeQueueSources
  # Hands out scripted batches (an Exception in the script is raised by that receive),
  # records every call, and stops `consumer` when the script runs out; that last receive is
  # not recorded. `failing` names calls that raise; `lost` names messages a visibility
  # change no longer holds.
  class Scripted
    include Fleet::Control::QueueSource

    attr_reader :calls
    attr_accessor :consumer, :failing, :lost

    def initialize(batches)
      @batches = batches
      @calls = []
      @failing = []
      @lost = []
    end

    def receive(max:, wait_seconds:, visibility_seconds:)
      batch = @batches.shift
      return [].tap { consumer.stop } if batch.nil?

      @calls << [:receive, max, wait_seconds, visibility_seconds]
      raise batch if batch.is_a?(Exception)

      batch
    end

    def delete(message)
      @calls << [:delete, message.id]
      raise "delete failed" if failing.include?(:delete)
    end

    def change_visibility(messages, seconds)
      @calls << [:visibility, messages.map(&:id), seconds]
      raise "visibility failed" if failing.include?(:visibility)

      messages.reject { |m| lost.include?(m.id) }
    end
  end

  # An empty queue: every receive waits a moment and returns nothing. Given a `stuck`
  # queue, a receive reports on it and then blocks for seconds, ignoring stop.
  class Idle
    include Fleet::Control::QueueSource

    def initialize(stuck: nil)
      @stuck = stuck
    end

    def receive(max:, wait_seconds:, visibility_seconds:)
      @stuck&.push(:receiving)
      sleep(@stuck ? 5 : 0.005)
      []
    end

    def delete(_message) = nil

    def change_visibility(messages, _seconds) = messages
  end
end
