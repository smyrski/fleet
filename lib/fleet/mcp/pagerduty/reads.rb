# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/mcp/run_context"
require "fleet/mcp/pagerduty/client"
require "fleet/mcp/pagerduty/format"
require "fleet/mcp/pagerduty/scope"

module Fleet
  module MCP
    module Pagerduty
      # What every PagerDuty tool needs: the client, the run's scope, id checks and the
      # scope-checked incident fetch.
      class Operations
        extend T::Sig

        # PagerDuty object ids are short alphanumerics (PF9KMXH, Q2HSEC0VK4XUN2); anything
        # else would let an argument reach another path.
        ID = /\A[A-Za-z0-9]{1,40}\z/
        # How many pinned services a call looks up one by one (services, an escalation
        # policy check).
        MAX_PINNED_LOOKUPS = 25

        class Error < StandardError; end

        sig { params(client: Client, scope: Scope).void }
        def initialize(client:, scope:)
          @client = client
          @scope = scope
        end

        sig { params(value: T.untyped, what: String).returns(String) }
        def id!(value, what)
          text = value.to_s
          raise Error, "pagerduty: #{what} #{text.inspect} is not a PagerDuty id" unless ID.match?(text)

          text
        end

        # The incident, refused unless its service is in the run's scope.
        sig { params(incident_id: T.untyped).returns(Format::Obj) }
        def incident!(incident_id)
          id = id!(incident_id, "incident_id")
          incident = @client.get("/incidents/#{id}")["incident"]
          raise Error, "pagerduty: no incident #{id}" unless incident.is_a?(Hash)

          @scope.incident!(incident)
          incident
        end

        # The escalation policy ids of the pinned services.
        sig { returns(T::Array[String]) }
        def service_policies
          Array(@scope.services).first(MAX_PINNED_LOOKUPS).filter_map do |id|
            @client.get("/services/#{id!(id, 'service_id')}")["service"]&.dig("escalation_policy", "id")
          end
        end

        sig { params(value: T.untyped, default: Integer, max: Integer, min: Integer).returns(Integer) }
        def bounded(value, default, max, min: 1)
          (value.nil? ? default : Integer(value)).clamp(min, max)
        rescue ArgumentError, TypeError
          raise Error, "pagerduty: #{value.inspect} is not a number"
        end

        # since/until as PagerDuty takes them (ISO 8601), each only when given.
        sig { params(since: T.untyped, until_time: T.untyped).returns(Client::Params) }
        def range(since, until_time)
          { "since" => since, "until" => until_time }.filter_map do |name, value|
            next if value.nil? || value.to_s.strip.empty?

            stamp = value.to_s.strip
            raise Error, "pagerduty: #{name} must be ISO 8601, like 2026-11-12T18:00:00Z" unless
              stamp.match?(/\A\d{4}-\d{2}-\d{2}(T[\d:.]+(Z|[+-]\d{2}:?\d{2})?)?\z/)

            [name, stamp]
          end
        end
      end

      # The read tools (risk read, run with the read binding).
      class Reads < Operations
        extend T::Sig

        STATUSES = %w[triggered acknowledged resolved].freeze
        URGENCIES = %w[high low].freeze
        MAX_LIMIT = 100
        DEFAULT_LIMIT = 25
        # PagerDuty's classic pagination stops at offset + limit = 10000.
        MAX_OFFSET = 9_900
        ALERTS = 10
        LOG_ENTRIES = 20
        NOTES = 5

        sig do
          params(service_id: T.untyped, statuses: T.untyped, urgency: T.untyped, since: T.untyped,
                 until_time: T.untyped, limit: T.untyped, offset: T.untyped).returns(String)
        end
        def incidents(service_id: nil, statuses: nil, urgency: nil, since: nil, until_time: nil, limit: nil, # rubocop:disable Metrics/ParameterLists
                      offset: nil)
          size = bounded(limit, DEFAULT_LIMIT, MAX_LIMIT)
          start = bounded(offset, 0, MAX_OFFSET, min: 0)
          params = service_params(service_id) + list(statuses, STATUSES, "statuses[]") +
                   list(urgency, URGENCIES, "urgencies[]") + range(since, until_time) +
                   [["limit", size.to_s], ["offset", start.to_s], ["sort_by", "created_at:desc"], %w[time_zone UTC]]
          body = @client.get("/incidents", params)
          rows = Array(body["incidents"]).select { |i| i.is_a?(Hash) && @scope.service?(i.dig("service", "id")) }
          more = body["more"] == true ? "; more: call again with offset #{start + size}" : ""
          (["#{rows.size} incidents (offset #{start})#{more}"] + rows.map { |i| Format.incident_row(i) }).join("\n")
        end

        # One incident with its alerts, its latest timeline entries and notes.
        sig { params(incident_id: T.untyped).returns(String) }
        def incident(incident_id:)
          incident = incident!(incident_id)
          id = incident.fetch("id")
          alerts = @client.get("/incidents/#{id}/alerts", [["limit", ALERTS.to_s], ["sort_by", "created_at:desc"]])
          entries = @client.get("/incidents/#{id}/log_entries",
                                [["limit", LOG_ENTRIES.to_s], %w[is_overview true], %w[time_zone UTC]])
          notes = Array(@client.get("/incidents/#{id}/notes")["notes"]).last(NOTES)
          lines = Format.incident_detail(incident)
          lines += section("alerts", alerts, "alerts") { |a| Format.alert_row(a) }
          lines += section("timeline (latest first)", entries, "log_entries") { |e| Format.log_entry_row(e) }
          lines << "notes (latest #{NOTES}):" unless notes.empty?
          lines += notes.grep(Hash).map { |n| "  #{Format.note_row(n)}" }
          lines.join("\n")
        end

        # Who is on call now for a service (its escalation policy) or an escalation policy.
        sig { params(service_id: T.untyped, escalation_policy_id: T.untyped).returns(String) }
        def oncall(service_id: nil, escalation_policy_id: nil)
          policy = escalation_policy(service_id, escalation_policy_id)
          body = @client.get("/oncalls", [["escalation_policy_ids[]", policy], %w[earliest true], %w[time_zone UTC]])
          rows = Array(body["oncalls"]).grep(Hash).sort_by { |o| o["escalation_level"].to_i }
          (["on call now for escalation policy #{policy}:"] + rows.map { |o| Format.oncall_row(o) }).join("\n")
        end

        # Services and their integrations: the pinned ones when the agent pins services.
        sig { params(query: T.untyped, limit: T.untyped).returns(String) }
        def services(query: nil, limit: nil)
          size = bounded(limit, DEFAULT_LIMIT, MAX_LIMIT)
          found, more = @scope.services_pinned? ? pinned_services(query) : listed_services(query, size)
          rows = found.first(size).map { |s| Format.service_row(s) }
          (["#{rows.size} services#{'; more match: narrow the query' if more}"] + rows).join("\n")
        end

        # Recent change events (deploys, config changes) on a service, newest first.
        sig { params(service_id: T.untyped, since: T.untyped, until_time: T.untyped, limit: T.untyped).returns(String) }
        def change_events(service_id: nil, since: nil, until_time: nil, limit: nil)
          params = range(since, until_time) + [["limit", bounded(limit, DEFAULT_LIMIT, MAX_LIMIT).to_s]]
          events = Array(@client.get(change_events_path(service_id), params)["change_events"]).grep(Hash)
          if @scope.services_pinned?
            events = events.select { |e| Array(e["services"]).grep(Hash).any? { |s| @scope.service?(s["id"]) } }
          end
          events = events.sort_by { |e| e["timestamp"].to_s }.reverse
          (["#{events.size} change events"] + events.map { |e| Format.change_event_row(e) }).join("\n")
        end

        private

        # service_ids[] for the one service asked for, else for every pinned service.
        sig { params(service_id: T.untyped).returns(Client::Params) }
        def service_params(service_id)
          @scope.service!(service_id) unless service_id.nil?
          services = service_id.nil? ? Array(@scope.services) : [id!(service_id, "service_id")]
          services.map { |s| ["service_ids[]", s] }
        end

        sig { params(service_id: T.untyped).returns(String) }
        def change_events_path(service_id)
          unless service_id.nil?
            @scope.service!(service_id)
            return "/services/#{id!(service_id, 'service_id')}/change_events"
          end
          return "/change_events" unless @scope.services_pinned?

          raise RunContext::Refused, "pagerduty.change_events: service_id is required, one of " \
                                     "#{Array(@scope.services).join(', ')}"
        end

        sig { params(value: T.untyped, allowed: T::Array[String], name: String).returns(Client::Params) }
        def list(value, allowed, name)
          Array(value).map do |item|
            raise Error, "pagerduty: #{item.inspect} is not one of #{allowed.join(', ')}" unless allowed.include?(item)

            [name, item.to_s]
          end
        end

        sig do
          params(title: String, body: Format::Obj, key: String, block: T.proc.params(row: Format::Obj).returns(String))
            .returns(T::Array[String])
        end
        def section(title, body, key, &block)
          rows = Array(body[key]).grep(Hash)
          return [] if rows.empty?

          total = body["total"] || (body["more"] ? "more" : rows.size)
          ["#{title} (#{rows.size} of #{total}):"] + rows.map { |r| "  #{block.call(r)}" }
        end

        sig { params(service_id: T.untyped, policy_id: T.untyped).returns(String) }
        def escalation_policy(service_id, policy_id)
          raise Error, "pagerduty.oncall: give service_id or escalation_policy_id, not both" if
            !service_id.nil? && !policy_id.nil?

          if service_id.nil?
            raise Error, "pagerduty.oncall: give service_id or escalation_policy_id" if policy_id.nil?

            id = id!(policy_id, "escalation_policy_id")
            @scope.policy!(id) { service_policies }
            return id
          end
          @scope.service!(service_id)
          service = @client.get("/services/#{id!(service_id, 'service_id')}")["service"]
          id!(service.is_a?(Hash) ? service.dig("escalation_policy", "id") : nil, "escalation policy of #{service_id}")
        end

        sig { params(query: T.untyped).returns([T::Array[Format::Obj], T::Boolean]) }
        def pinned_services(query)
          services = Array(@scope.services).first(MAX_PINNED_LOOKUPS).filter_map do |id|
            @client.get("/services/#{id!(id, 'service_id')}", [["include[]", "integrations"]])["service"]
          end
          needle = query.to_s.downcase
          [services.grep(Hash).select { |s| s["name"].to_s.downcase.include?(needle) }, false]
        end

        sig { params(query: T.untyped, size: Integer).returns([T::Array[Format::Obj], T::Boolean]) }
        def listed_services(query, size)
          params = [["limit", size.to_s], %w[include[] integrations], %w[sort_by name]]
          params << ["query", query.to_s] unless query.nil? || query.to_s.empty?
          body = @client.get("/services", params)
          [Array(body["services"]).grep(Hash), body["more"] == true]
        end
      end
    end
  end
end
