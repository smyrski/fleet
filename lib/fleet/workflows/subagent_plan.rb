# typed: strict
# frozen_string_literal: true

require "fleet/contracts"
require "fleet/appa_identity"

module Fleet
  module Workflows
    # A subagent's effective plan (design §12): what the child declares intersected with
    # what its parent has, so a child can never gain a tool, credential, CLI pattern or
    # egress host its parent lacks. Pure; `subagent.prepare` applies it to the child
    # agent's deployed plan.
    #
    #   tools        the child's tools the parent also has (same name, source and server),
    #                with the parent's pinned arguments winning and approval required when
    #                either requires it. `ask_human` is dropped (a reply in the thread is
    #                routed to the parent), `finish` always stays, and the subagent builtins
    #                only while the derived `subagents` is enabled. An enforcing child
    #                keeps the runtime's `execute_remedy_plan` (its own or its parent's).
    #   credentials  the child's whose (engine, role, path, namespace) equals one of the
    #                parent's.
    #   mcp_servers  the child's whose every credential survived and that kept a tool;
    #                tools of a dropped server go too.
    #   cli          allow intersected, require_approval and deny united; `shell` only
    #                when both have it.
    #   sandbox      the child's, with egress and CLIs intersected.
    #   budget       the child's, capped at the parent's carve and remaining wallclock.
    #   approvals    the parent's: the child's approvals reach the parent's approvers.
    #   subagents    the child's, max_depth at most the parent's, enabled only if both are.
    #   flow_policy  the child's, enforcing when either enforces.
    #   output       no channel: a child is quiet unless its parent is verbose (RunInput).
    module SubagentPlan
      extend T::Sig

      ALWAYS = "finish"
      DROPPED = ["ask_human"].freeze
      SUBAGENT_BUILTINS = %w[spawn_subagent await_subagents].freeze
      SERVED = %w[mcp scripts].freeze # sources whose tools a server answers
      ENFORCE = "enforce"

      C = Contracts

      sig do
        params(parent: C::RunPlan, child: C::RunPlan, max_usd_micros: Integer, max_wallclock_seconds: Integer)
          .returns(C::RunPlan)
      end
      def self.derive(parent:, child:, max_usd_micros:, max_wallclock_seconds:)
        subagents = subagents(parent.subagents, child.subagents)
        credentials = child.credentials.select { |c| parent.credentials.any? { |p| same_credential?(c, p) } }
        kept = credentials.map(&:name)
        servers, tools = served(child, remedy(parent, child, tools(parent, child, subagents.enabled)), kept)
        C::RunPlan.from_hash(child.to_h.merge(
                               limits(parent, child),
                               "tools" => tools.map(&:to_h), "credentials" => credentials.map(&:to_h),
                               "mcp_servers" => servers.map(&:to_h), "subagents" => subagents.to_h,
                               "budget" => budget(child.budget, max_usd_micros, max_wallclock_seconds).to_h
                             ))
      end

      # The CLI, sandbox, approval, flow-policy and output fields of the derived plan.
      sig { params(parent: C::RunPlan, child: C::RunPlan).returns(T::Hash[String, T.untyped]) }
      def self.limits(parent, child)
        { "cli_policy" => cli_policy(parent.cli_policy, child.cli_policy).to_h,
          "sandbox" => sandbox(parent.sandbox, child.sandbox).to_h, "approvals" => approvals(parent).to_h,
          "flow_policy" => flow_policy(parent.flow_policy, child.flow_policy).to_h, "output_channel" => nil }
      end

      # The child's servers whose every credential survived and that kept a tool, and the
      # tools without the ones a dropped server would have answered.
      sig do
        params(child: C::RunPlan, tools: T::Array[C::ToolSchema], kept: T::Array[String])
          .returns([T::Array[C::McpServerSpec], T::Array[C::ToolSchema]])
      end
      def self.served(child, tools, kept)
        servers = child.mcp_servers.select do |s|
          (s.all_credentials - kept).empty? && tools.any? { |t| t.server == s.name }
        end
        names = servers.map(&:name)
        [servers, tools.reject { |t| SERVED.include?(t.source) && !names.include?(t.server.to_s) }]
      end

      sig { params(parent: C::RunPlan, child: C::RunPlan, subagents: T::Boolean).returns(T::Array[C::ToolSchema]) }
      def self.tools(parent, child, subagents)
        child.tools.filter_map do |tool|
          next tool if tool.name == ALWAYS
          next if DROPPED.include?(tool.name) || (SUBAGENT_BUILTINS.include?(tool.name) && !subagents)

          theirs = parent.tools.find { |p| p.name == tool.name && p.source == tool.source && p.server == tool.server }
          next if theirs.nil?

          C::ToolSchema.from_hash(tool.to_h.merge(
                                    "pinned_arguments" => tool.pinned_arguments.merge(theirs.pinned_arguments),
                                    "requires_approval" => tool.requires_approval || theirs.requires_approval
                                  ))
        end
      end

      # The runtime's remedy tool is no capability but the way out of a block: an enforcing
      # child keeps it (its own or its parent's) whichever side enforces, since every child
      # session starts untrusted (ADR-0012) and a write is blocked from its first call. Only
      # enforcing agents have it, so `tools` kept it when both sides did.
      sig do
        params(parent: C::RunPlan, child: C::RunPlan, tools: T::Array[C::ToolSchema]).returns(T::Array[C::ToolSchema])
      end
      def self.remedy(parent, child, tools)
        enforced = flow_policy(parent.flow_policy, child.flow_policy).enforcement == ENFORCE
        return tools if !enforced || tools.any? { |t| t.source == AppaIdentity::REMEDY_SOURCE }

        tools + (child.tools + parent.tools).select { |t| t.source == AppaIdentity::REMEDY_SOURCE }.first(1)
      end

      sig { params(mine: C::CredentialSpec, theirs: C::CredentialSpec).returns(T::Boolean) }
      def self.same_credential?(mine, theirs)
        mine.engine == theirs.engine && mine.role == theirs.role && mine.path == theirs.path &&
          mine.namespace == theirs.namespace && mine.cluster == theirs.cluster
      end

      sig { params(parent: C::CliPolicy, child: C::CliPolicy).returns(C::CliPolicy) }
      def self.cli_policy(parent, child)
        C::CliPolicy.new(allow: child.allow & parent.allow,
                         require_approval: child.require_approval | parent.require_approval,
                         deny: child.deny | parent.deny)
      end

      sig { params(parent: C::SandboxSpec, child: C::SandboxSpec).returns(C::SandboxSpec) }
      def self.sandbox(parent, child)
        C::SandboxSpec.from_hash(child.to_h.merge("egress" => child.egress & parent.egress,
                                                  "cli" => child.cli & parent.cli))
      end

      sig { params(child: C::Budget, max_usd_micros: Integer, max_wallclock_seconds: Integer).returns(C::Budget) }
      def self.budget(child, max_usd_micros, max_wallclock_seconds)
        C::Budget.from_hash(child.to_h.merge(
                              "max_usd_micros" => [child.max_usd_micros, max_usd_micros].min,
                              "max_wallclock_seconds" => [child.max_wallclock_seconds, max_wallclock_seconds].min
                            ))
      end

      sig { params(parent: C::SubagentSpec, child: C::SubagentSpec).returns(C::SubagentSpec) }
      def self.subagents(parent, child)
        C::SubagentSpec.from_hash(child.to_h.merge("enabled" => parent.enabled && child.enabled,
                                                   "max_depth" => [child.max_depth, parent.max_depth].min))
      end

      # The parent's approvers, posting where the parent's own approvals post: its approval
      # channel, else its output channel (the child has no output channel of its own).
      sig { params(parent: C::RunPlan).returns(C::ApprovalSpec) }
      def self.approvals(parent)
        spec = parent.approvals
        C::ApprovalSpec.from_hash(spec.to_h.merge("channel" => spec.channel || parent.output_channel))
      end

      sig { params(parent: C::FlowPolicySpec, child: C::FlowPolicySpec).returns(C::FlowPolicySpec) }
      def self.flow_policy(parent, child)
        return child unless parent.enforcement == ENFORCE

        C::FlowPolicySpec.from_hash(child.to_h.merge("enforcement" => ENFORCE))
      end
    end
  end
end
