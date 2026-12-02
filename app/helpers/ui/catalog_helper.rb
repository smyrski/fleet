# typed: strict
# frozen_string_literal: true

module Ui
  # Renderings for the agent catalog pages (design §17). What a plan says an agent may do is
  # shown by name only: credentials as name and engine (never a path, target, or injected
  # value), MCP servers without their environment, and trigger settings through
  # `Fleet::Redaction` plus URL user-info removal, so a secret pasted into agent.yaml does
  # not reach the page.
  module CatalogHelper
    extend T::Sig
    include FormatHelper

    URL_USERINFO = %r{\b([a-z][a-z0-9+.-]*://)[^/@\s]+@}i
    PPM_PER_PERCENT = 10_000

    sig { params(items: T::Array[String], empty: String).returns(String) }
    def list_or(items, empty = "none")
      items.empty? ? empty : items.join(", ")
    end

    # A trigger's settings other than its type, as compact JSON with secrets redacted.
    sig { params(trigger: T::Hash[String, T.untyped]).returns(String) }
    def trigger_config(trigger)
      redacted_json(trigger.except("type"))
    end

    # Settings (trigger config, pinned tool arguments) as compact JSON with secrets redacted.
    sig { params(settings: T::Hash[String, T.untyped]).returns(String) }
    def redacted_json(settings)
      settings.empty? ? "—" : JSON.generate(scrub_urls(Fleet::Redaction.scrub(settings)))
    end

    # The agent a `subagents.allowed` entry names: `team/name`, or a name in `team`.
    sig { params(allowed: String, team: String).returns(Fleet::Contracts::AgentRef) }
    def subagent_ref(allowed, team)
      other, name = allowed.split("/", 2)
      return Fleet::Contracts::AgentRef.new(team: team, name: allowed) if name.nil?

      Fleet::Contracts::AgentRef.new(team: other.to_s, name: name)
    end

    # "default-smart → anthropic/claude-sonnet-5-5, openai/gpt-5"; a name that is not an
    # alias (or no model config) renders as written.
    sig { params(name: String, routes: T::Hash[String, T::Array[String]]).returns(String) }
    def model_route(name, routes)
      targets = routes.fetch(name, [name])
      targets == [name] ? name : "#{name} → #{targets.join(', ')}"
    end

    # Parts per million as a percentage with up to four decimals, integer math only.
    sig { params(ppm: Integer).returns(String) }
    def ppm_percent(ppm)
      whole = ppm / PPM_PER_PERCENT
      fraction = (ppm % PPM_PER_PERCENT).to_s.rjust(4, "0").sub(/0+\z/, "")
      fraction.empty? ? "#{whole}%" : "#{whole}.#{fraction}%"
    end

    # The index's canary cell: "10% → sha256:abc…" or a dash.
    sig { params(rollout: T.nilable(Fleet::Registry::RolloutRecord)).returns(String) }
    def canary_summary(rollout)
      return "—" if rollout.nil?

      "#{rollout.spec.percent}% → #{short_hash(rollout.candidate_bundle_hash)}"
    end

    sig { params(tool: Fleet::Contracts::ToolSchema).returns(String) }
    def tool_flags(tool)
      flags = [tool.risk]
      flags << "approval" if tool.requires_approval
      flags << "not idempotent" unless tool.idempotent
      flags.join(", ")
    end

    # Where an MCP server runs: its URL (user-info removed) or its command.
    sig { params(server: Fleet::Contracts::McpServerSpec).returns(String) }
    def server_location(server)
      url = server.url
      url.nil? ? server.command.join(" ") : url.gsub(URL_USERINFO, "\\1#{Fleet::Redaction::REDACTED}@")
    end

    # A rollout's outcome: "active", or "promoted by alice: reason".
    sig { params(rollout: Fleet::Registry::RolloutRecord).returns(String) }
    def rollout_outcome(rollout)
      actor = rollout.actor.nil? ? "" : " by #{rollout.actor}"
      reason = rollout.reason.empty? ? "" : ": #{rollout.reason}"
      "#{rollout.status.tr('_', ' ')}#{actor}#{reason}"
    end

    # The version's role: "active", "canary candidate", or "inactive".
    sig do
      params(version: Fleet::Registry::AgentVersionRecord, rollout: T.nilable(Fleet::Rollout::Manager::Status))
        .returns(String)
    end
    def version_state(version, rollout)
      return "active" if version.active
      return "canary candidate" if rollout&.rollout&.candidate_bundle_hash == version.bundle_hash

      "inactive"
    end

    private

    sig { params(value: T.untyped).returns(T.untyped) }
    def scrub_urls(value)
      case value
      when Hash then value.transform_values { |v| scrub_urls(v) }
      when Array then value.map { |v| scrub_urls(v) }
      when String then value.gsub(URL_USERINFO, "\\1#{Fleet::Redaction::REDACTED}@")
      else value
      end
    end
  end
end
