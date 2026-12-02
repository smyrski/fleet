# typed: false
# frozen_string_literal: true

require "json"
require "rack"
require_relative "../../support/pagerduty_api"

module E2E
  # A small fake of the PagerDuty REST API v2 for the `pagerduty` tool service's e2e spec
  # (spec/e2e/pagerduty_tools_spec.rb), served from the spec process like the other
  # fakes. It keeps incidents, notes, services, on-calls and change events in memory with
  # v2-shaped objects (spec/support/pagerduty_api.rb), applies the writes the service makes
  # (acknowledge/resolve/escalate/reassign through PUT /incidents/<id>, notes, new
  # incidents with incident_key dedup) and records every request with its Authorization
  # and From headers, so a spec sees which credential the mount presented.
  class FakePagerduty
    INCIDENT = %r{\A/incidents/(?<id>\w+)(?<rest>/\w+)?\z}
    SERVICE = %r{\A/services/(?<id>\w+)(?<rest>/change_events)?\z}

    Request = Struct.new(:verb, :path, :query, :authorization, :from, :body, keyword_init: true)

    def initialize
      @mutex = Mutex.new
      @requests = []
      @incidents = {}
      @notes = Hash.new { |h, k| h[k] = [] }
      @services = { PagerdutyApi::PAYMENTS[0] => PagerdutyApi.service,
                    PagerdutyApi::SEARCH[0] => PagerdutyApi.service(id: PagerdutyApi::SEARCH[0],
                                                                    name: PagerdutyApi::SEARCH[1],
                                                                    policy: PagerdutyApi::SEARCH_POLICY) }
    end

    def requests = @mutex.synchronize { @requests.dup }
    def writes = requests.reject { |r| r.verb == "GET" }
    def notes(id) = @mutex.synchronize { @notes[id].dup }
    def incident(id) = @mutex.synchronize { @incidents[id]&.dup }

    # Adds an incident (PagerdutyApi.incident fields) with an alert, a timeline and a note.
    def seed(id, **fields)
      @mutex.synchronize do
        @incidents[id] = PagerdutyApi.incident(id: id, **fields)
        @notes[id] << PagerdutyApi.note(id: "N#{id}", content: "Paged by Prometheus.")
      end
    end

    def call(env)
      request = Rack::Request.new(env)
      body = request.body&.read.to_s
      record(request, env, body)
      return error(401, "Unauthorized") unless env["HTTP_AUTHORIZATION"].to_s.start_with?("Token token=")
      return error(400, "From header is missing") if request.request_method != "GET" && env["HTTP_FROM"].to_s.empty?

      @mutex.synchronize { route(request, body.empty? ? {} : JSON.parse(body)) }
    end

    private

    def record(request, env, body)
      @mutex.synchronize do
        @requests << Request.new(verb: request.request_method, path: request.path_info,
                                 query: Rack::Utils.parse_nested_query(request.query_string),
                                 authorization: env["HTTP_AUTHORIZATION"], from: env["HTTP_FROM"], body: body)
      end
    end

    def route(request, body)
      verb = request.request_method
      path = request.path_info
      query = Rack::Utils.parse_nested_query(request.query_string)
      if (match = INCIDENT.match(path)) then return incident_route(verb, match[:id], match[:rest], body) end
      if (match = SERVICE.match(path)) then return service_route(match[:id], match[:rest]) end

      case [verb, path]
      when %w[GET /incidents] then list_incidents(query)
      when %w[POST /incidents] then create(body.fetch("incident"))
      when %w[GET /oncalls] then json(200, oncalls(query))
      else error(404, "Not Found")
      end
    end

    def incident_route(verb, id, rest, body)
      incident = @incidents[id]
      return error(404, "Incident Not Found") if incident.nil?

      case [verb, rest]
      when ["GET", nil] then json(200, { "incident" => incident })
      when ["PUT", nil] then update(incident, body.fetch("incident"))
      when %w[GET /alerts] then json(200, alerts)
      when %w[GET /log_entries] then json(200, timeline)
      when %w[GET /notes] then json(200, { "notes" => @notes[id] })
      when %w[POST /notes] then add_note(incident, body.fetch("note"))
      else error(404, "Not Found")
      end
    end

    def service_route(id, rest)
      service = @services[id]
      return error(404, "Not Found") if service.nil?

      json(200, rest ? { "change_events" => [PagerdutyApi.change_event] } : { "service" => service })
    end

    def list_incidents(query)
      found = @incidents.values
      found = found.select { |i| query["service_ids"].include?(i.dig("service", "id")) } if query["service_ids"]
      found = found.select { |i| i["incident_key"] == query["incident_key"] } if query["incident_key"]
      limit = Integer(query.fetch("limit", "25"))
      offset = Integer(query.fetch("offset", "0"))
      json(200, { "incidents" => found.drop(offset).first(limit), "limit" => limit, "offset" => offset,
                  "more" => found.size > offset + limit, "total" => nil })
    end

    def update(incident, change)
      change.except("type").each do |field, value|
        case field
        when "assignments"
          incident["assignments"] = value.map do |a|
            { "assignee" => PagerdutyApi.ref("user", a.dig("assignee", "id"), "User") }
          end
        when "escalation_policy"
          incident["escalation_policy"] = PagerdutyApi.ref("escalation_policy", value["id"], "Policy")
        else incident[field] = value
        end
      end
      json(200, { "incident" => incident })
    end

    def add_note(incident, note)
      created = PagerdutyApi.note(id: "PN#{@notes.values.sum(&:size) + 1}", content: note.fetch("content"),
                                  user: ["PBOT001", "Fleet Bot"], created_at: Time.now.utc.iso8601)
      @notes[incident["id"]] << created
      json(201, { "note" => created })
    end

    def create(fields)
      key = fields["incident_key"]
      if @incidents.values.any? { |i| i["incident_key"] == key && i["status"] != "resolved" }
        return error(400, "Invalid Input Provided",
                     ["Open incident with matching dedup key already exists on this service"])
      end

      id = "QNEW#{@incidents.size}"
      @incidents[id] = PagerdutyApi.incident(id: id, title: fields["title"], key: key, number: 5000 + @incidents.size)
      json(201, { "incident" => @incidents[id] })
    end

    def alerts = { "alerts" => [PagerdutyApi.alert], "total" => 1 }

    def timeline
      { "log_entries" => [PagerdutyApi.log_entry(type: "notify_log_entry", summary: "Notified Dana Oncall by SMS",
                                                 created_at: "2026-11-12T18:45:30Z"),
                          PagerdutyApi.log_entry],
        "more" => false }
    end

    def oncalls(query)
      policy = Array(query["escalation_policy_ids"]).first
      return { "oncalls" => [] } unless policy == PagerdutyApi::PAYMENTS_POLICY[0]

      { "oncalls" => [PagerdutyApi.oncall(level: 2, user: PagerdutyApi::LEE),
                      PagerdutyApi.oncall(level: 1, user: PagerdutyApi::DANA)] }
    end

    def json(status, body) = [status, { "content-type" => "application/json" }, [JSON.generate(body)]]

    def error(status, message, errors = [])
      json(status, { "error" => { "message" => message, "code" => 2001, "errors" => errors } })
    end
  end
end
