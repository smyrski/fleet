# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/mcp/run_context"
require "fleet/mcp/pagerduty/reads"

module Fleet
  module MCP
    module Pagerduty
      # The write tools (run with the write binding, whose kv secret also holds `from`, the
      # PagerDuty user's email the change is attributed to). The platform records an approved
      # call's result after the effect (RunContext#once); a crash between the two runs the
      # effect again, so every write here is safe to repeat:
      #
      #   acknowledge, resolve   read the incident first and do nothing when it is already in
      #                          (or past) that state; PagerDuty's own update is idempotent too.
      #   reassign, escalate     set an absolute target (these users, that policy, that level),
      #                          never "the next one", and do nothing when the incident already
      #                          has it, so a repeat does not page anyone again.
      #   add_note               the note ends with a provenance line naming the run and the tool
      #                          call id; before posting, the incident's notes are searched for
      #                          that line and an existing note is returned instead.
      #   create_incident        sends incident_key `fleet-<run>-<call id>` (PagerDuty's dedup
      #                          key): looks it up first, and a dedup rejection on create is
      #                          answered with the incident that holds the key.
      #
      # Results carry ids, numbers and states only, never incident text, so a write's output
      # adds no untrusted content.
      class Writes < Operations
        extend T::Sig

        NOTE_MAX = 4_000
        TITLE_MAX = 255
        DETAILS_MAX = 8_000

        sig { params(client: Client, scope: Scope, run_id: String, call_id: T.nilable(String)).void }
        def initialize(client:, scope:, run_id:, call_id:)
          super(client: client, scope: scope)
          @run_id = run_id
          @call_id = call_id
        end

        sig { params(incident_id: T.untyped, content: T.untyped).returns(String) }
        def add_note(incident_id:, content:)
          text = content.to_s.strip
          raise Error, "pagerduty.add_note: content is empty" if text.empty?
          raise Error, "pagerduty.add_note: content is over #{NOTE_MAX} characters" if text.length > NOTE_MAX

          id = incident!(incident_id).fetch("id")
          mark = marker
          existing = Array(@client.get("/incidents/#{id}/notes")["notes"]).grep(Hash)
                                                                          .find { |n| n["content"].to_s.include?(mark) }
          return "note #{existing['id']} was already added to incident #{id} by this call" unless existing.nil?

          note = @client.post("/incidents/#{id}/notes", { "note" => { "content" => "#{text}\n\n#{mark}" } })["note"]
          "added note #{note.is_a?(Hash) ? note['id'] : '?'} to incident #{id}"
        end

        sig { params(incident_id: T.untyped).returns(String) }
        def acknowledge(incident_id:)
          incident = incident!(incident_id)
          case incident["status"]
          when "acknowledged" then "already acknowledged; #{Format.incident_state(incident)}"
          when "resolved" then "not acknowledged: #{Format.incident_state(incident)}"
          else "acknowledged; #{Format.incident_state(update(incident, { 'status' => 'acknowledged' }))}"
          end
        end

        sig { params(incident_id: T.untyped, resolution: T.untyped).returns(String) }
        def resolve(incident_id:, resolution: nil)
          incident = incident!(incident_id)
          return "already resolved; #{Format.incident_state(incident)}" if incident["status"] == "resolved"

          change = { "status" => "resolved" }
          change["resolution"] = Format.trim(resolution, NOTE_MAX) unless resolution.nil? || resolution.to_s.empty?
          "resolved; #{Format.incident_state(update(incident, change))}"
        end

        # Assigns the incident to these users, or to an escalation policy (one or the other).
        sig { params(incident_id: T.untyped, user_ids: T.untyped, escalation_policy_id: T.untyped).returns(String) }
        def reassign(incident_id:, user_ids: nil, escalation_policy_id: nil)
          users = Array(user_ids).map { |u| id!(u, "user id") }
          if users.empty? == escalation_policy_id.nil?
            raise Error, "pagerduty.reassign: give user_ids or escalation_policy_id, one of them"
          end

          incident = incident!(incident_id)
          return reassign_policy(incident, escalation_policy_id) if users.empty?

          current = Array(incident["assignments"]).grep(Hash).filter_map { |a| a.dig("assignee", "id") }
          return "already assigned; #{Format.incident_state(incident)}" if current.sort == users.sort

          assignments = users.map { |u| { "assignee" => { "id" => u, "type" => "user_reference" } } }
          "reassigned; #{Format.incident_state(update(incident, { 'assignments' => assignments }))}"
        end

        # Sets the incident's escalation level (an absolute level, so a repeat is a no-op).
        sig { params(incident_id: T.untyped, escalation_level: T.untyped).returns(String) }
        def escalate(incident_id:, escalation_level:)
          level = bounded(escalation_level, 1, 20)
          incident = incident!(incident_id)
          raise Error, "pagerduty.escalate: incident #{incident['id']} is resolved" if incident["status"] == "resolved"
          return "already at level #{level}; #{Format.incident_state(incident)}" if
            incident["escalation_level"].to_i == level

          "escalated; #{Format.incident_state(update(incident, { 'escalation_level' => level }))}"
        end

        sig do
          params(service_id: T.untyped, title: T.untyped, urgency: T.untyped, details: T.untyped,
                 escalation_policy_id: T.untyped).returns(String)
        end
        def create_incident(service_id:, title:, urgency: nil, details: nil, escalation_policy_id: nil)
          @scope.service!(service_id)
          service = id!(service_id, "service_id")
          key = incident_key
          found = by_key(key)
          return "already created by this call; #{Format.incident_state(found)}" unless found.nil?

          body = new_incident(service, title, urgency, details, escalation_policy_id, key)
          begin
            created = @client.post("/incidents", { "incident" => body })["incident"]
          rescue Client::Error => e
            raise unless e.status == 400 && (found = by_key(key))

            return "already created by this call; #{Format.incident_state(found)}"
          end
          "created; #{Format.incident_state(created.is_a?(Hash) ? created : {})}"
        end

        private

        sig { params(incident: Format::Obj, policy_id: T.untyped).returns(String) }
        def reassign_policy(incident, policy_id)
          policy = id!(policy_id, "escalation_policy_id")
          @scope.policy!(policy) { service_policies }
          return "already on escalation policy #{policy}; #{Format.incident_state(incident)}" if
            incident.dig("escalation_policy", "id") == policy

          reference = { "id" => policy, "type" => "escalation_policy_reference" }
          "reassigned to escalation policy #{policy}; " \
            "#{Format.incident_state(update(incident, { 'escalation_policy' => reference }))}"
        end

        # PUT /incidents/<id> with `change`; the updated incident.
        sig { params(incident: Format::Obj, change: Format::Obj).returns(Format::Obj) }
        def update(incident, change)
          id = incident.fetch("id")
          body = @client.put("/incidents/#{id}", { "incident" => { "type" => "incident_reference" }.merge(change) })
          updated = body["incident"]
          updated.is_a?(Hash) ? updated : incident.merge(change)
        end

        sig do
          params(service: String, title: T.untyped, urgency: T.untyped, details: T.untyped, policy_id: T.untyped,
                 key: String).returns(Format::Obj)
        end
        def new_incident(service, title, urgency, details, policy_id, key) # rubocop:disable Metrics/ParameterLists
          text = title.to_s.strip
          raise Error, "pagerduty.create_incident: title is empty" if text.empty?
          raise Error, "pagerduty.create_incident: urgency must be high or low" unless [nil, "high",
                                                                                        "low"].include?(urgency)

          body = { "type" => "incident", "title" => text[0, TITLE_MAX], "incident_key" => key,
                   "service" => { "id" => service, "type" => "service_reference" } }
          body["urgency"] = urgency unless urgency.nil?
          body["body"] = { "type" => "incident_body", "details" => details.to_s[0, DETAILS_MAX] } unless details.nil?
          unless policy_id.nil?
            policy = id!(policy_id, "escalation_policy_id")
            @scope.policy!(policy) { service_policies }
            body["escalation_policy"] = { "id" => policy, "type" => "escalation_policy_reference" }
          end
          body
        end

        # The incident holding `key`, whatever its status, or nil.
        sig { params(key: String).returns(T.nilable(Format::Obj)) }
        def by_key(key)
          found = Array(@client.get("/incidents", [["incident_key", key], %w[date_range all]])["incidents"]).grep(Hash)
          found.find { |i| i["incident_key"] == key }
        end

        sig { returns(String) }
        def incident_key
          "fleet-#{@run_id}-#{call_id!('create_incident')}"
        end

        # The provenance line a note ends with; it also makes the note findable on a repeat.
        sig { returns(String) }
        def marker
          "(added by fleet run #{@run_id}, tool call #{call_id!('add_note')})"
        end

        sig { params(tool: String).returns(String) }
        def call_id!(tool)
          @call_id || raise(RunContext::Refused, "pagerduty.#{tool} needs the tool call id (X-Fleet-Tool-Call) " \
                                                 "to be safe to repeat; none was sent")
        end
      end
    end
  end
end
