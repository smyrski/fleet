# typed: strict
# frozen_string_literal: true

require "time"
require "sorbet-runtime"

module Fleet
  module MCP
    class Prometheus
      # Compact, model-friendly text for Prometheus HTTP API v1 results (ADR-0011 §1).
      # Sample values stay the strings Prometheus returned ("0.25", "NaN", "+Inf"); nothing is
      # converted to a float. Timestamps are read as exact rationals of their JSON text.
      #
      #   vector   one row per series: value, then the series' labels
      #   matrix   each series' labels once, then its values on the query's step grid, `-`
      #            where it has no sample
      #   scalar   the value and its time
      module Shape
        extend T::Sig

        MAX_VECTOR_SERIES = 500
        MAX_MATRIX_SERIES = 50
        ANNOTATION_CHARS = 300

        # The query_range grid: first evaluation time (unix seconds), step and point count.
        class Grid < T::Struct
          const :start, Integer
          const :step, Integer
          const :points, Integer
        end

        sig { params(metric: T.untyped).returns(String) }
        def self.labels(metric)
          return "{}" unless metric.is_a?(Hash)

          name = metric["__name__"]
          pairs = metric.except("__name__").map { |k, v| "#{k}=#{v.to_s.inspect}" }
          "#{name}{#{pairs.join(', ')}}"
        end

        sig { params(value: T.untyped).returns(String) }
        def self.time(value)
          seconds = Rational(value.to_s)
          Time.at(seconds).utc.iso8601(seconds.denominator == 1 ? 0 : 3)
        rescue ArgumentError, TypeError, ZeroDivisionError
          value.to_s
        end

        # An RFC3339 time from the API, to the second.
        sig { params(value: T.untyped).returns(String) }
        def self.stamp(value)
          Time.iso8601(value.to_s).utc.iso8601
        rescue ArgumentError
          value.to_s
        end

        # `data` of an instant query.
        sig { params(data: T.untyped).returns(String) }
        def self.instant(data)
          type = data.is_a?(Hash) ? data["resultType"] : nil
          result = data.is_a?(Hash) ? data["result"] : nil
          case type
          when "vector" then vector(Array(result))
          when "scalar", "string" then "#{type} at #{time(Array(result)[0])}: #{Array(result)[1]}"
          when "matrix" then matrix(Array(result), nil)
          else "no result"
          end
        end

        sig { params(result: T::Array[T.untyped]).returns(String) }
        def self.vector(result)
          samples = T.let(result.grep(Hash), T::Array[T::Hash[String, T.untyped]])
          first = samples.first
          return "vector: no series" if first.nil?

          lines = T.let(["vector: #{samples.size} series at #{time(Array(first['value'] || first['histogram'])[0])}"],
                        T::Array[T.nilable(String)])
          lines.concat(vector_rows(samples.first(MAX_VECTOR_SERIES)))
          lines << more(samples.size, MAX_VECTOR_SERIES)
          lines.compact.join("\n")
        end

        # Value then labels, the values padded to one width.
        sig { params(samples: T::Array[T::Hash[String, T.untyped]]).returns(T::Array[String]) }
        def self.vector_rows(samples)
          rows = samples.map { |s| [sample_value(s["value"], s["histogram"]), labels(s["metric"])] }
          width = rows.map { |value, _| value.size }.max.to_i
          rows.map { |value, series| "#{value.ljust(width)}  #{series}" }
        end

        # `grid` nil (a range vector from an instant query): each series' samples as time=value.
        sig { params(result: T::Array[T.untyped], grid: T.nilable(Grid)).returns(String) }
        def self.matrix(result, grid)
          series = result.grep(Hash)
          return "matrix: no series" if series.empty?

          lines = T.let([matrix_header(series.size, grid)], T::Array[T.nilable(String)])
          series.first(MAX_MATRIX_SERIES).each_with_index do |s, index|
            lines << "[#{index + 1}] #{labels(s['metric'])}"
            lines << "    #{grid.nil? ? pairs(s) : row(s, grid)}"
          end
          lines << more(series.size, MAX_MATRIX_SERIES)
          lines.compact.join("\n")
        end

        sig { params(count: Integer, grid: T.nilable(Grid)).returns(String) }
        def self.matrix_header(count, grid)
          return "matrix: #{count} series, samples as time=value" if grid.nil?

          last = grid.start + (grid.step * (grid.points - 1))
          "matrix: #{count} series, #{grid.points} points from #{time(grid.start)} to #{time(last)} every " \
            "#{grid.step}s (point i is at start + i*#{grid.step}s; - is no sample)"
        end

        sig { params(series: T::Hash[String, T.untyped], grid: Grid).returns(String) }
        def self.row(series, grid)
          cells = Array.new(grid.points, "-")
          samples(series).each do |ts, value|
            index = ((Rational(ts.to_s) - grid.start) / grid.step).floor
            cells[index] = value if index >= 0 && index < grid.points
          end
          cells.join(" ")
        end

        sig { params(series: T::Hash[String, T.untyped]).returns(String) }
        def self.pairs(series)
          samples(series).map { |ts, value| "#{time(ts)}=#{value}" }.join(" ")
        end

        # [timestamp, value text] for float samples and native histograms alike.
        sig { params(series: T::Hash[String, T.untyped]).returns(T::Array[[T.untyped, String]]) }
        def self.samples(series)
          floats = Array(series["values"]).map { |ts, value| [ts, value.to_s] }
          histograms = Array(series["histograms"]).map { |ts, h| [ts, histogram(h)] }
          floats + histograms
        end

        sig { params(value: T.untyped, histogram: T.untyped).returns(String) }
        def self.sample_value(value, histogram)
          return Array(value)[1].to_s if histogram.nil?

          histogram(Array(histogram)[1])
        end

        sig { params(histogram: T.untyped).returns(String) }
        def self.histogram(histogram)
          return "histogram" unless histogram.is_a?(Hash)

          "histogram(count=#{histogram['count']},sum=#{histogram['sum']})"
        end

        sig { params(total: Integer, shown: Integer).returns(T.nilable(String)) }
        def self.more(total, shown)
          return nil if total <= shown

          "... #{total - shown} more series not shown; aggregate (sum by, topk) or narrow the selector"
        end

        # `data.alerts` of /api/v1/alerts, firing before pending, oldest first.
        sig { params(alerts: T::Array[T.untyped]).returns(String) }
        def self.alerts(alerts)
          return "no alerts" if alerts.empty?

          sorted = alerts.sort_by { |a| [a["state"] == "firing" ? 0 : 1, a["activeAt"].to_s] }
          counts = sorted.map { |a| a["state"] }.tally.map { |state, n| "#{n} #{state}" }.join(", ")
          ["alerts: #{counts}", *sorted.flat_map { |alert| alert_lines(alert) }].join("\n")
        end

        sig { params(alert: T::Hash[String, T.untyped]).returns(T::Array[String]) }
        def self.alert_lines(alert)
          all = alert["labels"].is_a?(Hash) ? alert["labels"] : {}
          rest = all.except("alertname", "severity")
          line = "#{alert['state']} since #{stamp(alert['activeAt'])}  #{all['alertname']}"
          line += "  severity=#{all['severity']}" if all.key?("severity")
          line += "  #{labels(rest)}  value=#{alert['value']}"
          [line, *annotations(alert["annotations"])]
        end

        sig { params(annotations: T.untyped).returns(T::Array[String]) }
        def self.annotations(annotations)
          return [] unless annotations.is_a?(Hash)

          %w[summary description].filter_map do |key|
            text = annotations[key]
            next if text.nil? || text.to_s.strip.empty?

            "  #{key}: #{clip(text.to_s.gsub(/\s+/, ' ').strip, ANNOTATION_CHARS)}"
          end
        end

        sig { params(text: String, chars: Integer).returns(String) }
        def self.clip(text, chars)
          text.size > chars ? "#{text[0, chars]}..." : text
        end

        # `data.groups` of /api/v1/rules, already filtered.
        sig { params(groups: T::Array[T::Hash[String, T.untyped]]).returns(String) }
        def self.rules(groups)
          return "no rules" if groups.empty?

          groups.flat_map do |group|
            ["group #{group['name']} (#{group['file']}, every #{group['interval']}s)",
             *Array(group["rules"]).flat_map { |rule| rule_lines(rule) }]
          end.join("\n")
        end

        sig { params(rule: T::Hash[String, T.untyped]).returns(T::Array[String]) }
        def self.rule_lines(rule)
          head = if rule["type"] == "alerting"
                   active = Array(rule["alerts"]).size
                   "  alert #{rule['name']} [#{rule['state'] || 'inactive'}, #{active} active]" \
                     "#{" for #{rule['duration']}s" if rule['duration'].to_i.positive?}"
                 else
                   "  record #{rule['name']}"
                 end
          static = rule["labels"].is_a?(Hash) && !rule["labels"].empty? ? " #{labels(rule['labels'])}" : ""
          lines = ["#{head}#{static}", "    expr: #{rule['query'].to_s.gsub(/\s+/, ' ').strip}"]
          lines << "    health #{rule['health']}: #{rule['lastError']}" unless [nil, "ok",
                                                                                "unknown"].include?(rule["health"])
          lines
        end

        # Active targets: a count per scrape pool, then the `listed` ones.
        sig do
          params(targets: T::Array[T::Hash[String, T.untyped]], listed: T::Array[T::Hash[String, T.untyped]],
                 limit: Integer).returns(String)
        end
        def self.targets(targets, listed, limit)
          return "no targets" if targets.empty?

          lines = ["targets: #{health_counts(targets)} in #{targets.map { |t| t['scrapePool'] }.uniq.size} pools"]
          targets.group_by { |t| t["scrapePool"] }.sort_by { |pool, _| pool.to_s }.each do |pool, members|
            lines << "pool #{pool}: #{health_counts(members)}"
          end
          listed.first(limit).each { |target| lines << target_line(target) }
          lines << "... #{listed.size - limit} more targets not shown; narrow with pool" if listed.size > limit
          lines.join("\n")
        end

        sig { params(targets: T::Array[T::Hash[String, T.untyped]]).returns(String) }
        def self.health_counts(targets)
          targets.map { |t| t["health"] || "unknown" }.tally.sort.map { |health, n| "#{n} #{health}" }.join(", ")
        end

        sig { params(target: T::Hash[String, T.untyped]).returns(String) }
        def self.target_line(target)
          line = "#{target['health'].to_s.upcase}  #{target['scrapePool']}  #{target['scrapeUrl']}  " \
                 "#{labels(target['labels'])}  last scrape #{stamp(target['lastScrape'])}"
          error = target["lastError"].to_s
          error.empty? ? line : "#{line}  error: #{clip(error, ANNOTATION_CHARS)}"
        end
      end
    end
  end
end
