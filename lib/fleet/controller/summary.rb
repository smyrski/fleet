# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/contracts"
require "fleet/schema/agent_manifest"

module Fleet
  module Controller
    # What a reviewer needs to see about an agent version (design §5.4 step 6): the tools
    # it can call, the credentials it holds, its budget and triggers. `Summary.diff`
    # compares two of them for the PR comment and flags privilege increases.
    class Summary < T::Struct
      extend T::Sig

      class Credential < T::Struct
        include Contracts::Serializable

        const :name, String
        const :engine, String
        const :require_approval, T::Boolean
      end

      include Contracts::Serializable

      const :agent, String
      const :tools, T::Array[String]
      const :tools_requiring_approval, T::Array[String]
      const :mutating_tools, T::Array[String]
      const :mcp_servers, T::Array[String]
      const :cli, T::Array[String]
      const :credentials, T::Array[Credential]
      const :budget, T::Hash[String, T.untyped]
      const :triggers, T::Array[String]
      const :egress, T::Array[String]
      const :enforcement, String

      sig { params(manifest: Schema::AgentManifest, plan: Contracts::RunPlan).returns(Summary) }
      def self.from_plan(manifest, plan)
        all, approval, mutating = tool_names(plan)
        new(
          agent: manifest.agent.to_s, tools: all, tools_requiring_approval: approval, mutating_tools: mutating,
          mcp_servers: plan.mcp_servers.map(&:name).sort, cli: manifest.tools.cli.commands.sort,
          credentials: credentials_of(manifest), budget: plan.budget.to_h,
          triggers: manifest.triggers.map(&:type).sort, egress: plan.sandbox.egress.sort,
          enforcement: plan.flow_policy.enforcement
        )
      end

      # [all tools, tools requiring approval, mutating tools], each sorted by name.
      sig { params(plan: Contracts::RunPlan).returns([T::Array[String], T::Array[String], T::Array[String]]) }
      def self.tool_names(plan)
        [plan.tools, plan.tools.select(&:requires_approval), plan.tools.reject { |t| t.risk == Contracts::Risk::READ }]
          .map { |list| list.map(&:name).sort }
          .then { |all, approval, mutating| [all, approval, mutating] }
      end

      sig { params(manifest: Schema::AgentManifest).returns(T::Array[Credential]) }
      def self.credentials_of(manifest)
        creds = manifest.credentials.map do |c|
          Credential.new(name: c.name, engine: c.engine, require_approval: c.require_approval)
        end
        creds.sort_by(&:name)
      end

      # A base with nothing in it, so a first version diffs as "everything added" without
      # counting its own enforcement mode as a relaxation.
      sig { params(head: Summary).returns(Summary) }
      def self.empty_like(head)
        new(agent: head.agent, tools: [], tools_requiring_approval: [], mutating_tools: [], mcp_servers: [], cli: [],
            credentials: [], budget: {}, triggers: [], egress: [], enforcement: head.enforcement)
      end

      # The change between a base (merged) summary and the head (proposed) one. A nil base
      # reports everything as added.
      class Diff < T::Struct
        include Contracts::Serializable

        const :added_tools, T::Array[String]
        const :removed_tools, T::Array[String]
        const :added_credentials, T::Array[String]
        const :removed_credentials, T::Array[String]
        const :budget_changes, T::Hash[String, T::Array[T.untyped]] # field => [old, new]
        const :added_triggers, T::Array[String]
        const :removed_triggers, T::Array[String]
        const :added_egress, T::Array[String]
        const :privilege_increased, T::Boolean
      end

      sig { params(base: T.nilable(Summary), head: Summary).returns(Diff) }
      def self.diff(base, head)
        base ||= empty_like(head)
        base_creds = base.credentials.map(&:name)
        head_creds = head.credentials.map(&:name)
        partial = Diff.new(
          added_tools: head.tools - base.tools, removed_tools: base.tools - head.tools,
          added_credentials: head_creds - base_creds, removed_credentials: base_creds - head_creds,
          budget_changes: budget_changes(base, head),
          added_triggers: head.triggers - base.triggers, removed_triggers: base.triggers - head.triggers,
          added_egress: head.egress - base.egress, privilege_increased: false
        )
        partial.with(privilege_increased: privilege_increased?(base, head, partial))
      end

      sig { params(base: Summary, head: Summary).returns(T::Hash[String, T::Array[T.untyped]]) }
      def self.budget_changes(base, head)
        head.budget.filter_map { |k, v| [k, [base.budget[k], v]] unless base.budget[k] == v }.to_h
      end

      # New mutating tools, credentials or egress, a bigger budget, or relaxing enforcement.
      sig { params(base: Summary, head: Summary, diff: Diff).returns(T::Boolean) }
      def self.privilege_increased?(base, head, diff)
        return true if diff.added_tools.intersect?(head.mutating_tools)
        return true if !diff.added_credentials.empty? || !diff.added_egress.empty?
        return true if diff.budget_changes.any? do |_, (old, new)|
          old.is_a?(Numeric) && new.is_a?(Numeric) && new > old
        end

        base.enforcement == "enforce" && head.enforcement == "observe"
      end
    end
  end
end
