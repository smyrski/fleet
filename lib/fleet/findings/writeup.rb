# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"

module Fleet
  module Findings
    # Findings as investigation write-up sections (templates/notion/investigation.yaml,
    # design §9.7): what `notion__create_writeup` is filled with so the agent does not
    # restate what it already reported.
    module Writeup
      extend T::Sig

      Doc = T.type_alias { T::Hash[String, T.untyped] }

      # The write-up template these findings fill.
      TEMPLATE = "investigation"

      # summary, impact, timeline, evidence, root_cause and follow_ups (from the action
      # items); sections with nothing to say are left out.
      sig { params(findings: Doc).returns(Doc) }
      def self.fields(findings)
        fields = T.let({ "summary" => findings["summary"].to_s }, Doc)
        fields["impact"] = findings["impact"] if findings["impact"]
        root = findings["root_cause"]
        fields["root_cause"] = root_cause_line(root, findings["status"].to_s) if root
        { "timeline" => timeline_lines(findings), "evidence" => evidence_lines(findings),
          "follow_ups" => Array(findings["action_items"]).map { |item| action_line(item) } }.each do |key, lines|
          fields[key] = lines unless lines.empty?
        end
        fields
      end

      # create_writeup's arguments with every investigation section the model left out
      # (or empty) filled from the findings; sections the model wrote win. Other templates,
      # and arguments without a fields object, are returned unchanged.
      sig { params(arguments: Doc, findings: Doc).returns(Doc) }
      def self.fill(arguments, findings)
        given = arguments.fetch("fields", {})
        return arguments unless arguments["template"] == TEMPLATE && given.is_a?(Hash)

        filled = fields(findings).merge(given) do |_key, ours, theirs|
          theirs.nil? || theirs == "" || theirs == [] ? ours : theirs
        end
        arguments.merge("fields" => filled)
      end

      # "<statement> (confidence N%)", marked unconfirmed until the agent identified it.
      sig { params(root: Doc, status: String).returns(String) }
      def self.root_cause_line(root, status)
        confirmed = %w[investigating inconclusive].include?(status) ? " (unconfirmed)" : ""
        "#{root['statement']} (confidence #{root['confidence']}%)#{confirmed}"
      end

      # "[p1, follow_up] title: detail (owner: x, done)"
      sig { params(item: Doc).returns(String) }
      def self.action_line(item)
        line = "[#{item['priority']}, #{item['kind']}] #{item['title']}"
        line << ": #{item['detail']}" if item["detail"]
        notes = [item["owner"] && "owner: #{item['owner']}", item["status"] == "open" ? nil : item["status"]].compact
        line << " (#{notes.join(', ')})" unless notes.empty?
        line
      end

      sig { params(findings: Doc).returns(T::Array[String]) }
      def self.timeline_lines(findings)
        Array(findings["timeline"]).map { |e| [e["at"], e["event"]].compact.join(" — ") }
      end

      # The root cause's evidence, then each confirmed hypothesis's, as "source: detail".
      sig { params(findings: Doc).returns(T::Array[String]) }
      def self.evidence_lines(findings)
        items = Array(findings.dig("root_cause", "evidence"))
        Array(findings["hypotheses"]).each { |h| items += Array(h["evidence"]) if h["status"] == "confirmed" }
        items.map { |e| [e["source"], e["detail"]].compact.join(": ") }.uniq
      end
    end
  end
end
