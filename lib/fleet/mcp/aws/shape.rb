# typed: strict
# frozen_string_literal: true

require "time"
require "yaml"
require "sorbet-runtime"

module Fleet
  module MCP
    module Aws
      # Output shaping: aligned rows, ISO times, cut strings, plain data for YAML, and the
      # output cap. Numbers are printed as the SDK returned them (no arithmetic on floats).
      module Shape
        extend T::Sig

        # Rows under a header, columns padded to their widest cell; "(none)" for no rows.
        sig { params(headers: T::Array[String], rows: T::Array[T::Array[T.untyped]]).returns(String) }
        def self.table(headers, rows)
          return "(none)" if rows.empty?

          cells = [headers, *rows.map { |row| row.map { |c| cell(c) } }]
          widths = headers.each_index.map { |i| cells.map { |row| row[i].to_s.length }.max.to_i }
          cells.map { |row| row.each_with_index.map { |c, i| c.to_s.ljust(widths.fetch(i)) }.join("  ").rstrip }
               .join("\n")
        end

        sig { params(value: T.untyped).returns(String) }
        def self.cell(value)
          text = value.is_a?(Time) ? time(value) : value.to_s
          text.empty? ? "-" : text.gsub(/\s+/, " ")
        end

        sig { params(value: T.untyped).returns(String) }
        def self.time(value)
          value.is_a?(Time) ? value.utc.iso8601 : value.to_s
        end

        # At most `max` characters of a single line.
        sig { params(text: T.untyped, max: Integer).returns(String) }
        def self.cut(text, max)
          line = text.to_s.gsub(/\s+/, " ").strip
          line.length > max ? "#{line[0, max]}..." : line
        end

        # An AWS tag list (structs with key and value) as a Hash.
        sig { params(list: T.untyped).returns(T::Hash[String, String]) }
        def self.tags(list)
          Array(list).to_h { |tag| [tag.key.to_s, tag.value.to_s] }
        end

        # SDK data as plain YAML-able values: string keys, times as ISO strings.
        sig { params(value: T.untyped).returns(T.untyped) }
        def self.plain(value)
          case value
          when Hash then value.to_h { |k, v| [k.to_s, plain(v)] }
          when Array then value.map { |v| plain(v) }
          when Struct then plain(value.to_h)
          when Time then time(value)
          when Symbol then value.to_s
          else value
          end
        end

        sig { params(value: T.untyped).returns(String) }
        def self.yaml(value)
          YAML.dump(plain(value)).delete_prefix("---\n").delete_prefix("--- ")
        end

        # The text, cut at a line boundary to fit `max_bytes`, with a note saying so.
        sig { params(text: String, max_bytes: Integer).returns(String) }
        def self.cap(text, max_bytes)
          return text if text.bytesize <= max_bytes

          head = T.must(text.byteslice(0, max_bytes)).scrub("")
          cut = head.rindex("\n")
          head = T.must(head[0, cut]) unless cut.nil? || cut.zero?
          "#{head}\n[truncated: #{text.bytesize} bytes in all; narrow the call (ids, a filter, a shorter range " \
            "or a lower limit)]"
        end
      end

      # Times in tool arguments: a duration back from now (30m, 2h, 7d), an ISO 8601 time, or
      # Unix seconds. Integer seconds throughout.
      module Times
        extend T::Sig

        UNITS = T.let({ "s" => 1, "m" => 60, "h" => 3600, "d" => 86_400 }.freeze, T::Hash[String, Integer])
        DURATION = /\A(\d+)([smhd])\z/

        sig { params(value: T.untyped, now: Time, default: Time).returns(Time) }
        def self.at(value, now, default)
          text = value.to_s.strip
          return default if text.empty?

          seconds = duration(text)
          return Time.at(now.to_i - seconds).utc unless seconds.nil?
          return Time.at(Integer(text, 10)).utc if text.match?(/\A\d+\z/)

          Time.iso8601(text).utc
        rescue ArgumentError
          raise Error, "#{text.inspect} is not a time: give a duration back from now (30m, 2h, 7d), an ISO 8601 " \
                       "time or Unix seconds"
        end

        sig { params(text: String).returns(T.nilable(Integer)) }
        def self.duration(text)
          match = DURATION.match(text)
          match.nil? ? nil : Integer(match[1], 10) * UNITS.fetch(match[2].to_s)
        end
      end
    end
  end
end
