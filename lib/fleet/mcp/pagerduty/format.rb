# typed: strict
# frozen_string_literal: true

require "json"
require "sorbet-runtime"

module Fleet
  module MCP
    module Pagerduty
      # Compact, model-friendly text for PagerDuty v2 objects: one row per incident, alert,
      # log entry, on-call, service or change event, with free text trimmed. Everything here
      # is external content (titles, details, notes are written by integrations and people),
      # which is why every read tool's contract lowers trust.
      module Format
        extend T::Sig

        TITLE = 160
        DETAILS = 800
        NOTE = 400
        SUMMARY = 200

        Obj = T.type_alias { T::Hash[String, T.untyped] }

        # "Q2HSEC0VK4XUN2 #4211 [triggered high P1] Payments API (PF9KMXH) created 2026-...Z
        #  assigned Dana Oncall: payments-api: 5xx rate above 5% for 10m"
        sig { params(incident: Obj).returns(String) }
        def self.incident_row(incident)
          flags = [incident["status"], incident["urgency"], incident.dig("priority", "summary")].compact.join(" ")
          assigned = assignees(incident)
          "#{incident['id']} ##{incident['number']} [#{flags}] #{ref(incident['service'])} " \
            "created #{incident['created_at']}#{" assigned #{assigned}" unless assigned.empty?}: " \
            "#{trim(incident['title'], TITLE)}"
        end

        # The ids, number and state of an incident, with no free text: what a write returns.
        sig { params(incident: Obj).returns(String) }
        def self.incident_state(incident)
          "incident #{incident['id']} (##{incident['number']}) is #{incident['status']}, " \
            "escalation level #{incident['escalation_level'] || '?'}, assigned #{assignee_ids(incident)}"
        end

        sig { params(incident: Obj).returns(String) }
        def self.assignees(incident)
          Array(incident["assignments"]).grep(Hash).filter_map { |a| a.dig("assignee", "summary") }.join(", ")
        end

        sig { params(incident: Obj).returns(String) }
        def self.assignee_ids(incident)
          ids = Array(incident["assignments"]).grep(Hash).filter_map { |a| a.dig("assignee", "id") }
          ids.empty? ? "nobody" : ids.join(", ")
        end

        # The header block of one incident.
        sig { params(incident: Obj).returns(T::Array[String]) }
        def self.incident_detail(incident)
          policy = incident["escalation_policy"]
          lines = [incident_row(incident),
                   "url: #{incident['html_url']}",
                   "escalation: #{ref(policy)} level #{incident['escalation_level'] || '?'}",
                   "incident_key: #{incident['incident_key']}"]
          changed = incident["last_status_change_at"]
          lines << "last change: #{changed} by #{ref(incident['last_status_change_by'])}" if changed
          details = incident.dig("body", "details")
          lines << "details: #{trim(details.is_a?(String) ? details : JSON.generate(details), DETAILS)}" if details
          lines
        end

        sig { params(alert: Obj).returns(String) }
        def self.alert_row(alert)
          "#{alert['id']} [#{alert['status']} #{alert['severity']}] #{alert['created_at']} " \
            "#{trim(alert['summary'], SUMMARY)}"
        end

        sig { params(entry: Obj).returns(String) }
        def self.log_entry_row(entry)
          who = entry.dig("agent", "summary")
          "#{entry['created_at']} #{entry['type'].to_s.delete_suffix('_log_entry')}" \
            "#{" by #{who}" if who}: #{trim(entry['summary'], SUMMARY)}"
        end

        sig { params(note: Obj).returns(String) }
        def self.note_row(note)
          "#{note['created_at']} #{note.dig('user', 'summary')}: #{trim(note['content'], NOTE)}"
        end

        sig { params(oncall: Obj).returns(String) }
        def self.oncall_row(oncall)
          schedule = oncall["schedule"]
          window = oncall["end"] ? "until #{oncall['end']}" : "permanent"
          "level #{oncall['escalation_level']}: #{ref(oncall['user'])}" \
            "#{" via #{ref(schedule)}" if schedule} #{window}"
        end

        sig { params(service: Obj).returns(String) }
        def self.service_row(service)
          integrations = Array(service["integrations"]).grep(Hash).map do |i|
            "#{i['summary'] || i['name']} (#{i['type'].to_s.delete_suffix('_reference')})"
          end
          "#{service['id']} #{trim(service['name'] || service['summary'], TITLE)} [#{service['status']}] " \
            "escalation #{ref(service['escalation_policy'])}" \
            "#{" integrations: #{integrations.join(', ')}" unless integrations.empty?}"
        end

        sig { params(event: Obj).returns(String) }
        def self.change_event_row(event)
          services = Array(event["services"]).grep(Hash).filter_map { |s| s["id"] }.join(",")
          source = event["source"] ? " source #{event['source']}" : ""
          links = Array(event["links"]).grep(Hash).filter_map { |l| l["href"] }.first(2)
          details = event["custom_details"]
          "#{event['timestamp']} [#{services}]#{source}: #{trim(event['summary'], SUMMARY)}" \
            "#{" links #{links.join(' ')}" unless links.empty?}" \
            "#{" details #{trim(JSON.generate(details), SUMMARY)}" if details.is_a?(Hash) && !details.empty?}"
        end

        # "Payments API (PF9KMXH)" for a v2 reference.
        sig { params(reference: T.untyped).returns(String) }
        def self.ref(reference)
          return "-" unless reference.is_a?(Hash)

          name = reference["summary"] || reference["name"]
          name ? "#{name} (#{reference['id']})" : reference["id"].to_s
        end

        # One line, at most `max` characters.
        sig { params(text: T.untyped, max: Integer).returns(String) }
        def self.trim(text, max)
          line = text.to_s.gsub(/\s+/, " ").strip
          line.length > max ? "#{line[0, max - 3]}..." : line
        end
      end
    end
  end
end
