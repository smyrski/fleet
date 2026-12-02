# typed: strict
# frozen_string_literal: true

require "time"
require "sorbet-runtime"

module Fleet
  module MCP
    class Prometheus
      # Time and duration arguments, in integer unix seconds (Prometheus' own resolution for
      # an evaluation time is milliseconds; agents do not need it).
      module Times
        extend T::Sig

        class Error < StandardError; end

        UNITS = T.let({ "s" => 1, "m" => 60, "h" => 3600, "d" => 86_400, "w" => 604_800 }.freeze,
                      T::Hash[String, Integer])
        DURATION = /\A(?:\d+[smhdw])+\z/
        # Steps a query_range grid is rounded up to, so the times line up for a reader.
        NICE_STEPS = [1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600, 7200, 10_800, 21_600, 43_200,
                      86_400].freeze

        # "15m", "1h30m" or plain seconds ("30"); nil when `text` is neither.
        sig { params(text: String).returns(T.nilable(Integer)) }
        def self.duration(text)
          return Integer(text, 10) if text.match?(/\A\d+\z/)
          return nil unless text.match?(DURATION)

          text.scan(/(\d+)([smhdw])/).sum do |pair|
            count, unit = T.cast(pair, [String, String])
            Integer(count, 10) * UNITS.fetch(unit)
          end
        end

        # A time argument: RFC3339, unix seconds (a fraction is dropped), "now", or a duration
        # before now ("15m" or "-15m"). `default` when it is blank.
        sig { params(value: T.nilable(String), default: Integer, now: Integer).returns(Integer) }
        def self.at(value, default, now)
          text = value.to_s.strip
          return default if text.empty?
          return now if text == "now"
          return Integer(T.must(text[/\A\d+/]), 10) if text.match?(/\A\d+(\.\d+)?\z/)

          ago = duration(text.delete_prefix("-"))
          return now - ago unless ago.nil?

          Time.iso8601(text).to_i
        rescue ArgumentError
          raise Error, "invalid time #{value.inspect}; use RFC3339, unix seconds, now, or a duration like 1h"
        end

        # The query_range grid for [from, to]: the given step, or a nice one that gives about
        # `default_points`, widened (with a note saying so) when it would give more than `max_points`.
        sig do
          params(from: Integer, to: Integer, step: T.nilable(String), default_points: Integer, max_points: Integer)
            .returns([Shape::Grid, T.nilable(String)])
        end
        def self.grid(from, to, step, default_points, max_points)
          span = to - from
          text = step.to_s.strip
          given = text.empty? ? nil : duration(text)
          raise Error, "invalid step #{step.inspect}; use seconds or a duration like 30s or 5m" if
            !text.empty? && (given.nil? || given.zero?)

          chosen = given || nice_step(ceil_div(span, default_points - 1))
          note = nil
          if (span / chosen) + 1 > max_points
            widened = nice_step(ceil_div(span, max_points - 1))
            note = "step widened from #{chosen}s to #{widened}s to keep at most #{max_points} points per series"
            chosen = widened
          end
          [Shape::Grid.new(start: from, step: chosen, points: (span / chosen) + 1), note]
        end

        sig { params(a: Integer, b: Integer).returns(Integer) }
        def self.ceil_div(a, b)
          (a + b - 1) / b
        end

        # The smallest nice step at least `seconds` long (whole days past the table).
        sig { params(seconds: Integer).returns(Integer) }
        def self.nice_step(seconds)
          NICE_STEPS.find { |step| step >= seconds } || (((seconds + 86_399) / 86_400) * 86_400)
        end
      end
    end
  end
end
