# typed: strict
# frozen_string_literal: true

require "json"
require "sorbet-runtime"
require "fleet/mcp/run_context"
require "fleet/mcp/aws/services"
require "fleet/mcp/aws/shape"
require "fleet/mcp/aws/scope"

module Fleet
  module MCP
    module Aws
      # cloudtrail_events and health_events, with the read binding, as compact rows.
      class Reads
        extend T::Sig

        DEFAULT_RANGE = 3600
        DEFAULT_LIMIT = 50
        MAX_EVENTS = 200
        MAX_HEALTH = 100
        TRAIL_PAGE = 50
        DESCRIPTION_CHARS = 4000

        sig { params(now: Time).void }
        def initialize(now:)
          @now = now
        end

        # CloudTrail LookupEvents (management events of the last 90 days, in the call's region),
        # optionally for one lookup attribute, newest first.
        sig { params(scope: Scope).returns(String) }
        def cloudtrail_events(scope)
          params = trail_params(scope.args)
          client = scope.client("cloudtrail")
          events = trail_pages(client, params, limit(scope.args, MAX_EVENTS))
          Shape.table(%w[TIME EVENT SOURCE USER RESOURCES ERROR], events.map { |e| trail_row(e) })
        end

        # AWS Health events for the call's region (and global services), or one event's details.
        # AWS Health is served from us-east-1 and needs a Business, Enterprise On-Ramp or
        # Enterprise Support plan.
        sig { params(scope: Scope).returns(String) }
        def health_events(scope)
          args = scope.args
          client = scope.client("health", endpoint_region: Services::HEALTH_REGION)
          arn = args["event_arn"]&.to_s
          return health_event(scope, client, arn) unless arn.nil?

          filter = health_filter(scope)
          answer = health_call(scope, "DescribeEvents") do
            client.describe_events(filter: filter, max_results: limit(args, MAX_HEALTH))
          end
          rows = Array(answer.events).map do |e|
            [e.status_code, e.service, e.event_type_code, e.region, e.start_time, e.last_updated_time, e.arn]
          end
          Shape.table(%w[STATUS SERVICE TYPE REGION START UPDATED ARN], rows)
        end

        private

        sig { params(args: T::Hash[String, T.untyped], max: Integer).returns(Integer) }
        def limit(args, max)
          value = args["limit"].nil? ? DEFAULT_LIMIT : Integer(args["limit"])
          value.clamp(1, max)
        end

        sig { params(args: T::Hash[String, T.untyped]).returns(T::Hash[Symbol, T.untyped]) }
        def trail_params(args)
          params = T.let({ start_time: Times.at(args["since"], @now, Time.at(@now.to_i - DEFAULT_RANGE).utc),
                           end_time: Times.at(args["until"], @now, @now) }, T::Hash[Symbol, T.untyped])
          attribute = args["attribute"]&.to_s
          return params if attribute.nil?
          raise Error, "aws.cloudtrail_events: value is required with attribute" if args["value"].to_s.empty?

          params.merge(lookup_attributes: [{ attribute_key: attribute, attribute_value: args["value"].to_s }])
        end

        sig do
          params(client: T.untyped, params: T::Hash[Symbol, T.untyped], limit: Integer).returns(T::Array[T.untyped])
        end
        def trail_pages(client, params, limit)
          events = T.let([], T::Array[T.untyped])
          token = T.let(nil, T.nilable(String))
          loop do
            page = params.merge(max_results: [TRAIL_PAGE, limit - events.size].min)
            page[:next_token] = token unless token.nil?
            answer = Services.invoke("cloudtrail.LookupEvents") { client.lookup_events(**page) }
            events.concat(Array(answer.events))
            token = answer.next_token
            break if token.to_s.empty? || events.size >= limit
          end
          events.first(limit)
        end

        sig { params(event: T.untyped).returns(T::Array[T.untyped]) }
        def trail_row(event)
          resources = Array(event.resources).first(3).map do |r|
            "#{r.resource_type.to_s.split('::').last}:#{r.resource_name}"
          end
          [event.event_time, event.event_name, event.event_source.to_s.delete_suffix(".amazonaws.com"),
           event.username, resources.join(","), trail_error(event.cloud_trail_event)]
        end

        # The errorCode in a CloudTrail record's JSON, if any.
        sig { params(record: T.untyped).returns(String) }
        def trail_error(record)
          parsed = JSON.parse(record.to_s)
          parsed.is_a?(Hash) ? parsed["errorCode"].to_s : ""
        rescue JSON::ParserError
          ""
        end

        sig { params(scope: Scope).returns(T::Hash[Symbol, T.untyped]) }
        def health_filter(scope)
          args = scope.args
          wanted = Array(args["status"] || %w[open upcoming]).map(&:to_s)
          filter = T.let({ regions: [scope.region, "global"], event_status_codes: wanted },
                         T::Hash[Symbol, T.untyped])
          filter[:services] = [args["service"].to_s.upcase] unless args["service"].to_s.empty?
          filter
        end

        sig { params(scope: Scope, client: T.untyped, arn: String).returns(String) }
        def health_event(scope, client, arn)
          answer = health_call(scope, "DescribeEventDetails") { client.describe_event_details(event_arns: [arn]) }
          detail = Array(answer.successful_set).first
          raise Error, "aws.health_events: no event #{arn}" if detail.nil?

          event = detail.event
          unless [scope.region, "global"].include?(event.region)
            raise RunContext::Refused, "aws.health_events: event #{arn} is in #{event.region}, outside region " \
                                       "#{scope.region}"
          end
          ["#{event.status_code} #{event.service} #{event.event_type_code} (#{event.region})",
           "start #{Shape.time(event.start_time)}, updated #{Shape.time(event.last_updated_time)}",
           Shape.cut(detail.event_description&.latest_description, DESCRIPTION_CHARS)].join("\n")
        end

        # A Health call, with the plain answer to an account without the support plan it needs.
        sig { params(scope: Scope, operation: String, block: T.proc.returns(T.untyped)).returns(T.untyped) }
        def health_call(scope, operation, &block)
          Services.invoke("health.#{operation}") { block.call }
        rescue ApiError => e
          raise unless e.code == "SubscriptionRequiredException"

          raise Error, "aws.health_events: the AWS Health API needs a Business, Enterprise On-Ramp or Enterprise " \
                       "Support plan, and account #{scope.identity.account} has none (SubscriptionRequiredException)"
        end
      end
    end
  end
end
