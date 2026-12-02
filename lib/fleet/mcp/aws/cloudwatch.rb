# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/mcp/aws/services"
require "fleet/mcp/aws/shape"
require "fleet/mcp/aws/scope"

module Fleet
  module MCP
    module Aws
      # cloudwatch_metrics and cloudwatch_alarms, with the read binding, as compact rows.
      class CloudWatch
        extend T::Sig

        DEFAULT_RANGE = 3600
        DEFAULT_POINTS = 60
        MAX_POINTS = 250
        MAX_SERIES = 20
        # CloudWatch periods below a minute (high-resolution metrics); longer ones are minutes.
        SHORT_PERIODS = [1, 5, 10, 30].freeze
        DEFAULT_ALARMS = 50
        MAX_ALARMS = 100
        REASON_CHARS = 160
        COMPARISON = T.let({ "GreaterThanOrEqualToThreshold" => ">=", "GreaterThanThreshold" => ">",
                             "LessThanThreshold" => "<", "LessThanOrEqualToThreshold" => "<=" }.freeze,
                           T::Hash[String, String])

        sig { params(now: Time).void }
        def initialize(now:)
          @now = now
        end

        # GetMetricData for one metric (namespace, metric_name, dimensions, stat) or a metric
        # math / SEARCH expression, on a period that keeps each series at most MAX_POINTS points.
        sig { params(scope: Scope).returns(String) }
        def cloudwatch_metrics(scope)
          args = scope.args
          from = Times.at(args["start"], @now, Time.at(@now.to_i - DEFAULT_RANGE).utc)
          to = Times.at(args["end"], @now, @now)
          span = to.to_i - from.to_i
          raise Error, "aws.cloudwatch_metrics: start must be before end" unless span.positive?

          period, note = period(span, args["period"])
          query = metric_query(args, period)
          client = scope.client("cloudwatch")
          answer = Services.invoke("cloudwatch.GetMetricData") do
            client.get_metric_data(metric_data_queries: [query], start_time: from, end_time: to,
                                   scan_by: "TimestampAscending", max_datapoints: MAX_POINTS * MAX_SERIES)
          end
          header = "#{query_label(args)} period #{period}s, #{Shape.time(from)} to #{Shape.time(to)}"
          [header, note, *series(answer)].compact.join("\n")
        end

        # Alarms in a state (default ALARM), metric and composite, as rows.
        sig { params(scope: Scope).returns(String) }
        def cloudwatch_alarms(scope)
          params = alarm_params(scope.args)
          client = scope.client("cloudwatch")
          answer = Services.invoke("cloudwatch.DescribeAlarms") { client.describe_alarms(**params) }
          rows = Array(answer.metric_alarms).map { |a| metric_alarm(a) } +
                 Array(answer.composite_alarms).map { |a| composite_alarm(a) }
          Shape.table(%w[STATE NAME WATCHES CONDITION SINCE REASON], rows)
        end

        private

        sig { params(args: T::Hash[String, T.untyped]).returns(T::Hash[Symbol, T.untyped]) }
        def alarm_params(args)
          state = (args["state"] || "ALARM").to_s
          limit = args["limit"].nil? ? DEFAULT_ALARMS : Integer(args["limit"])
          params = T.let({ alarm_types: %w[MetricAlarm CompositeAlarm], max_records: limit.clamp(1, MAX_ALARMS) },
                         T::Hash[Symbol, T.untyped])
          params[:state_value] = state unless state == "any"
          params[:alarm_name_prefix] = args["name_prefix"].to_s unless args["name_prefix"].to_s.empty?
          params
        end

        # The period to ask for and a note when a requested one was widened.
        sig { params(span: Integer, requested: T.untyped).returns([Integer, T.nilable(String)]) }
        def period(span, requested)
          if requested.nil?
            per = ceil_div(span, DEFAULT_POINTS)
            return [per <= 60 ? 60 : ceil_div(per, 60) * 60, nil]
          end

          asked = Integer(requested)
          unless SHORT_PERIODS.include?(asked) || (asked.positive? && (asked % 60).zero?)
            raise Error, "aws.cloudwatch_metrics: period must be 1, 5, 10, 30 or a multiple of 60 seconds"
          end
          return [asked, nil] if ceil_div(span, asked) <= MAX_POINTS

          wide = ceil_div(ceil_div(span, MAX_POINTS), 60) * 60
          [wide, "(period widened from #{asked}s to #{wide}s to keep at most #{MAX_POINTS} points per series)"]
        end

        sig { params(numerator: Integer, denominator: Integer).returns(Integer) }
        def ceil_div(numerator, denominator)
          (numerator + denominator - 1) / denominator
        end

        sig { params(args: T::Hash[String, T.untyped], period: Integer).returns(T::Hash[Symbol, T.untyped]) }
        def metric_query(args, period)
          expression = args["expression"].to_s
          return { id: "q", expression: expression, period: period, return_data: true } unless expression.empty?

          namespace = args["namespace"].to_s
          name = args["metric_name"].to_s
          if namespace.empty? || name.empty?
            raise Error, "aws.cloudwatch_metrics: give namespace and metric_name (or an expression)"
          end

          dimensions = (args["dimensions"] || {}).map { |k, v| { name: k.to_s, value: v.to_s } }
          { id: "m", return_data: true,
            metric_stat: { metric: { namespace: namespace, metric_name: name, dimensions: dimensions },
                           period: period, stat: (args["stat"] || "Average").to_s } }
        end

        sig { params(args: T::Hash[String, T.untyped]).returns(String) }
        def query_label(args)
          expression = args["expression"].to_s
          return "expression #{expression}," unless expression.empty?

          dims = (args["dimensions"] || {}).map { |k, v| "#{k}=#{v}" }.join(",")
          "#{args['namespace']} #{args['metric_name']} {#{dims}} #{args['stat'] || 'Average'},"
        end

        # Each series, then notes on what was left out.
        sig { params(answer: T.untyped).returns(T::Array[String]) }
        def series(answer)
          results = Array(answer.metric_data_results)
          out = results.first(MAX_SERIES).map { |r| one_series(r) }
          out << "(#{results.size - MAX_SERIES} more series not shown)" if results.size > MAX_SERIES
          out << "(more data: narrow the range)" unless answer.next_token.to_s.empty?
          out.empty? ? ["(no data)"] : out
        end

        # A series' label and status, then "time value" rows as CloudWatch returned them.
        sig { params(result: T.untyped).returns(String) }
        def one_series(result)
          stamps = Array(result.timestamps).first(MAX_POINTS)
          values = Array(result.values)
          rows = stamps.each_with_index.map { |t, i| "#{Shape.time(t)}  #{values[i]}" }
          status = result.status_code == "Complete" ? "" : " (#{result.status_code})"
          notes = Array(result.messages).map { |m| "note: #{m.value}" }
          ["#{result.label}#{status}: #{stamps.size} points", *rows, *notes].join("\n")
        end

        sig { params(alarm: T.untyped).returns(T::Array[T.untyped]) }
        def metric_alarm(alarm)
          dims = Array(alarm.dimensions).map { |d| "#{d.name}=#{d.value}" }.join(",")
          watches = if alarm.metric_name.to_s.empty?
                      "metric math (#{Array(alarm.metrics).size} metrics)"
                    else
                      "#{alarm.namespace} #{alarm.metric_name} {#{dims}} #{alarm.statistic || alarm.extended_statistic}"
                    end
          op = COMPARISON[alarm.comparison_operator.to_s] || alarm.comparison_operator
          condition = "#{op} #{alarm.threshold} for #{alarm.evaluation_periods}x#{alarm.period}s"
          [alarm.state_value, alarm.alarm_name, watches, condition, alarm.state_updated_timestamp,
           Shape.cut(alarm.state_reason, REASON_CHARS)]
        end

        sig { params(alarm: T.untyped).returns(T::Array[T.untyped]) }
        def composite_alarm(alarm)
          [alarm.state_value, alarm.alarm_name, "composite", Shape.cut(alarm.alarm_rule, 80),
           alarm.state_updated_timestamp, Shape.cut(alarm.state_reason, REASON_CHARS)]
        end
      end
    end
  end
end
