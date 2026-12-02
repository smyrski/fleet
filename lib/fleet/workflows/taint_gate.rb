# typed: strict
# frozen_string_literal: true

require "fleet/contracts"
require "fleet/taint"
require "fleet/workflows/policy"
require "fleet/workflows/state"

module Fleet
  module Workflows
    # The workflow's half of taint escalation (Fleet::Taint, design §16): the YAML policy's
    # decision for a call, escalated when the call needs more trust than the run holds, and
    # the run's trust as its calls finish (State#trust, State#tainted_by).
    #
    # A call the YAML policy allows but whose contract needs a rank the run lost becomes a
    # workflow-raised approval (source `taint`) unless the OpenAPPA runtime enforces for
    # this agent: then the runtime blocks it and offers `fleet-approval`, whose approval the
    # gateway opens, and the workflow raising its own would ask the person twice. A call
    # the YAML policy already holds for approval keeps that decision, and its reason says
    # what made it tainted. Deterministic: it reads only the plan and the state.
    class TaintGate
      extend T::Sig

      ENFORCE = "enforce"

      sig { params(input: Contracts::RunInput, state: State).void }
      def initialize(input, state)
        @input = input
        @state = state
      end

      sig { params(call: Contracts::ToolCall, tool: Contracts::ToolSchema).returns(Contracts::PolicyDecision) }
      def decide(call, tool)
        yaml = Policy.evaluate(tool: tool, call: call, cli_policy: @input.plan.cli_policy)
        required = shortfall(tool, yaml.action)
        return yaml if required.nil? || yaml.action == Policy::DENY

        why = Taint.explain(tool.name, required, @state.trust, @state.tainted_by)
        if yaml.action == Policy::REQUIRE_APPROVAL
          Contracts::PolicyDecision.new(action: yaml.action, source: yaml.source, reason: "#{yaml.reason}; #{why}")
        elsif runtime_enforces?
          yaml
        else
          Contracts::PolicyDecision.new(action: Policy::REQUIRE_APPROVAL, source: Taint::SOURCE, reason: why)
        end
      end

      # The untrusted inputs an approval of this call names: the run's, when they are why
      # the call needs a person; none otherwise.
      sig { params(call: Contracts::ToolCall, tool: Contracts::ToolSchema).returns(T::Array[String]) }
      def sources(call, tool)
        yaml = Policy.evaluate(tool: tool, call: call, cli_policy: @input.plan.cli_policy)
        shortfall(tool, yaml.action).nil? ? [] : @state.tainted_by
      end

      # A call finished: a tool whose contract lowers trust leaves the run at the lower rank
      # and is remembered as an untrusted input.
      sig { params(call: Contracts::ToolCall).void }
      def finished(call)
        spec = @input.plan.taint
        return unless Taint.source?(spec, call.name)

        @state.trust = Taint.after(spec, @state.trust, call.name)
        @state.tainted_by = Taint.remember(@state.tainted_by, Taint.describe(@state.turn, call))
      end

      private

      # The rank the call needs and the run lacks, or nil.
      sig { params(tool: Contracts::ToolSchema, yaml_action: String).returns(T.nilable(String)) }
      def shortfall(tool, yaml_action)
        spec = @input.plan.taint
        required = Taint.required(spec, tool, yaml_action)
        Taint.short?(spec, @state.trust, required) ? required : nil
      end

      # The runtime only knows the taint it saw. Its session starts at the policy's starting
      # label, the plan's start rank (ADR-0012), so it knows the taint every run starts
      # with; a subagent that inherited a lower rank than that (RunInput#trust, design §12;
      # only under a plan with no start rank) holds it in a session that started higher,
      # so the workflow escalates for that run even under enforcement.
      sig { returns(T::Boolean) }
      def runtime_enforces?
        spec = @input.plan.taint
        @input.plan.flow_policy.enforcement == ENFORCE && Taint.rank(spec, @input.trust) >= Taint.rank(spec, spec.start)
      end
    end
  end
end
