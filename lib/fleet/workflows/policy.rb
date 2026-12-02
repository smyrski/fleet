# typed: strict
# frozen_string_literal: true

require "fleet/contracts"

module Fleet
  module Workflows
    # Pure evaluation of the YAML tool policy against one tool call (design §8.2: the check
    # lives in the workflow because it is deterministic). Shell commands are matched against
    # the CliPolicy in the order deny, require_approval, allow, with a default of deny; a
    # pipeline is split into segments and every segment must pass. Other tools use the
    # catalog's `requires_approval` flag and the risk default (destructive always needs an
    # approval). Decisions carry source "yaml"; OpenAPPA decisions come from the sandbox.
    module Policy
      extend T::Sig

      SOURCE = "yaml"
      ALLOW = "allow"
      DENY = "deny"
      REQUIRE_APPROVAL = "require_approval"
      SHELL_SOURCE = "shell"
      SEGMENT_SPLIT = /\s*(?:\|\||&&|\||;)\s*/

      sig do
        params(tool: Contracts::ToolSchema, call: Contracts::ToolCall, cli_policy: Contracts::CliPolicy)
          .returns(Contracts::PolicyDecision)
      end
      def self.evaluate(tool:, call:, cli_policy:)
        conflict = pinned_conflict(tool, call)
        return decision(DENY, "argument #{conflict} is pinned by the agent definition") if conflict

        if tool.source == SHELL_SOURCE
          shell_decision(call.arguments["command"].to_s, cli_policy)
        else
          catalog_decision(tool)
        end
      end

      sig { params(tool: Contracts::ToolSchema, call: Contracts::ToolCall).returns(T.nilable(String)) }
      def self.pinned_conflict(tool, call)
        tool.pinned_arguments.each do |key, value|
          next unless call.arguments.key?(key)
          return key if call.arguments[key] != value
        end
        nil
      end

      sig { params(tool: Contracts::ToolSchema).returns(Contracts::PolicyDecision) }
      def self.catalog_decision(tool)
        if tool.risk == Contracts::Risk::DESTRUCTIVE
          decision(REQUIRE_APPROVAL, "#{tool.name} is classified destructive")
        elsif tool.requires_approval
          decision(REQUIRE_APPROVAL, "#{tool.name} requires approval")
        else
          decision(ALLOW, "#{tool.name} allowed by catalog (risk #{tool.risk})")
        end
      end

      sig { params(command: String, cli_policy: Contracts::CliPolicy).returns(Contracts::PolicyDecision) }
      def self.shell_decision(command, cli_policy)
        segments = command.split(SEGMENT_SPLIT).map(&:strip).reject(&:empty?)
        return decision(DENY, "empty shell command") if segments.empty?

        needs_approval = T.let(nil, T.nilable(String))
        segments.each do |segment|
          action, pattern = classify_segment(segment, cli_policy)
          if action == DENY
            return decision(DENY,
                            "command #{segment.inspect} #{pattern ? "matches deny #{pattern}" : 'is not allowlisted'}")
          end

          if action == REQUIRE_APPROVAL
            needs_approval ||= "command #{segment.inspect} matches require_approval #{pattern}"
          end
        end
        needs_approval ? decision(REQUIRE_APPROVAL, needs_approval) : decision(ALLOW, "all segments allowlisted")
      end

      sig { params(segment: String, cli_policy: Contracts::CliPolicy).returns([String, T.nilable(String)]) }
      def self.classify_segment(segment, cli_policy)
        deny = first_match(cli_policy.deny, segment)
        return [DENY, deny] if deny

        approval = first_match(cli_policy.require_approval, segment)
        return [REQUIRE_APPROVAL, approval] if approval

        allow = first_match(cli_policy.allow, segment)
        allow ? [ALLOW, allow] : [DENY, nil]
      end

      sig { params(patterns: T::Array[String], segment: String).returns(T.nilable(String)) }
      def self.first_match(patterns, segment)
        patterns.find { |p| Regexp.new(p).match?(segment) }
      end

      sig { params(action: String, reason: String).returns(Contracts::PolicyDecision) }
      def self.decision(action, reason)
        Contracts::PolicyDecision.new(action: action, source: SOURCE, reason: reason)
      end
    end
  end
end
