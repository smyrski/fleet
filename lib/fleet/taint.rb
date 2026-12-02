# typed: strict
# frozen_string_literal: true

require "json"
require "sorbet-runtime"
require "fleet/contracts"

module Fleet
  # Taint-based approval escalation (design §16 "Taint escalation"): the trust half of the
  # run's OpenAPPA label as Fleet itself follows it. Every run starts untrusted, with its
  # trigger as the first untrusted input (ADR-0012, `initial`). Pure functions over the plan's
  # TaintSpec, which the controller resolves from the same contracts the generated
  # `appa.toml` carries (`delta.trust` lowers the run's trust, `requires.trust` is what a
  # call needs), so Fleet and the runtime read one policy:
  #
  # - The workflow (Workflows::TaintGate) follows the run's trust from the calls it
  #   finished and escalates a call that needs more trust than the run holds to a
  #   workflow-raised approval, where the runtime is not enforcing (an `observe` agent).
  #   Under enforcement the runtime blocks the call and offers `fleet-approval` instead.
  # - The gateway (Gateway::Authority) replays the run's recorded calls with `replay` to
  #   tell the approver which untrusted inputs led to an approval the runtime asked for.
  #
  # Shell is one tool with one contract, so the runtime cannot tell a write command from a
  # read. A command the YAML policy holds for approval is a write (design §5.4: a mutating
  # command must be `require_approval`), and a write needs the chain's top rank; such a
  # command is approved by a person regardless, so taint changes what the person is told.
  module Taint
    extend T::Sig

    # The PolicyDecision source of a call the workflow escalated for taint.
    SOURCE = "taint"
    # The audit event that records the taint a run starts with (ADR-0012).
    START_AUDIT = "taint.start"
    SHELL = "shell"
    REQUIRE_APPROVAL = "require_approval"
    # The untrusted inputs an approval names: the first ones, which lowered the trust.
    MAX_SOURCES = 5
    MAX_SOURCE_CHARS = 200

    # A rank's place in the chain, lowest first. A run that never read untrusted data
    # (nil) holds the top; an unknown rank counts as the top too.
    sig { params(spec: Contracts::TaintSpec, trust: T.nilable(String)).returns(Integer) }
    def self.rank(spec, trust)
      top = spec.trust_chain.size - 1
      trust.nil? ? top : spec.trust_chain.index(trust) || top
    end

    sig { params(spec: Contracts::TaintSpec).returns(T.nilable(String)) }
    def self.top(spec)
      spec.trust_chain.last
    end

    # The untrusted input a run starts with: its trigger (ADR-0012). The payload of every
    # source is external content, an API caller's and a Slack message's included.
    sig { params(trigger: Contracts::TriggerEvent).returns(String) }
    def self.trigger(trigger)
      "trigger: #{trigger.source} event #{trigger.id}"
    end

    # The run's trust and untrusted inputs before its first call: the plan's start rank,
    # because of the trigger, or what a subagent inherited when that is lower (design §12).
    # A plan with no start rank (built before runs started untrusted) keeps the inherited
    # taint alone.
    sig { params(spec: Contracts::TaintSpec, input: Contracts::RunInput).returns([T.nilable(String), T::Array[String]]) }
    def self.initial(spec, input)
      start = spec.start
      return [input.trust, input.tainted_by] if start.nil?

      trust = rank(spec, input.trust) < rank(spec, start) ? input.trust : start
      [trust, input.tainted_by.empty? ? [trigger(input.trigger)] : input.tainted_by]
    end

    # Whether a finished call of `tool` read untrusted data (its contract lowers trust).
    sig { params(spec: Contracts::TaintSpec, tool: String).returns(T::Boolean) }
    def self.source?(spec, tool)
      spec.lowers.key?(tool)
    end

    # The run's trust after a finished call of `tool`: the lower of the two ranks.
    sig { params(spec: Contracts::TaintSpec, trust: T.nilable(String), tool: String).returns(T.nilable(String)) }
    def self.after(spec, trust, tool)
      lowered = spec.lowers[tool]
      lowered && rank(spec, lowered) < rank(spec, trust) ? lowered : trust
    end

    # The rank a call needs: its contract's `requires.trust`, and for a shell command the
    # YAML policy holds for approval (a write) the chain's top.
    sig do
      params(spec: Contracts::TaintSpec, tool: Contracts::ToolSchema, yaml_action: String).returns(T.nilable(String))
    end
    def self.required(spec, tool, yaml_action)
      return top(spec) if tool.source == SHELL && yaml_action == REQUIRE_APPROVAL

      spec.requires[tool.name]
    end

    # Whether a run at `trust` lacks the `required` rank.
    sig { params(spec: Contracts::TaintSpec, trust: T.nilable(String), required: T.nilable(String)).returns(T::Boolean) }
    def self.short?(spec, trust, required)
      !required.nil? && rank(spec, trust) < rank(spec, required)
    end

    # One untrusted input as an approver reads it: the turn, the tool, what it was asked.
    sig { params(turn: Integer, call: Contracts::ToolCall).returns(String) }
    def self.describe(turn, call)
      asked = call.name == SHELL ? call.arguments["command"].to_s : JSON.generate(call.arguments)
      text = "turn #{turn}: #{call.name} #{asked}"
      text.length > MAX_SOURCE_CHARS ? "#{text[0, MAX_SOURCE_CHARS - 3]}..." : text
    end

    sig { params(sources: T::Array[String], source: String).returns(T::Array[String]) }
    def self.remember(sources, source)
      sources.size >= MAX_SOURCES ? sources : sources + [source]
    end

    # Why a call escalated, for the approval's reason and the call's recorded decision.
    sig do
      params(tool: String, required: String, trust: T.nilable(String), sources: T::Array[String]).returns(String)
    end
    def self.explain(tool, required, trust, sources)
      "taint: #{tool} needs #{required} data, and the run's trust is #{trust} since it read untrusted input " \
        "(#{sources.join('; ')})"
    end

    # The run's trust and untrusted inputs from its finished calls, oldest first, as
    # [turn, call] pairs (the gateway reads them from the registry), from the taint the run
    # started with (its `taint.start` audit event).
    sig do
      params(spec: Contracts::TaintSpec, finished: T::Array[[Integer, Contracts::ToolCall]],
             start: [T.nilable(String), T::Array[String]])
        .returns([T.nilable(String), T::Array[String]])
    end
    def self.replay(spec, finished, start = [nil, []])
      finished.reduce(start) do |(trust, sources), (turn, call)|
        next [trust, sources] unless source?(spec, call.name)

        [after(spec, trust, call.name), remember(sources, describe(turn, call))]
      end
    end
  end
end
