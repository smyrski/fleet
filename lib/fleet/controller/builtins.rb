# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/contracts"
require "fleet/findings"

module Fleet
  module Controller
    # Model-facing schemas for the platform built-in tools (design §9.5). These are
    # implemented by the workflow, not the sandbox, so they carry no server.
    module Builtins
      extend T::Sig

      STRING = T.let({ "type" => "string" }.freeze, T::Hash[String, T.untyped])

      sig do
        params(properties: T::Hash[String, T.untyped], required: T::Array[String]).returns(T::Hash[String, T.untyped])
      end
      def self.object(properties, required)
        { "type" => "object", "properties" => properties, "required" => required, "additionalProperties" => false }
      end

      DEFINITIONS = T.let({
        "ask_human" => [
          "Ask the humans in the conversation channel a question and wait for their reply. Use it when you " \
          "need information or a decision only a person can give; the run pauses until someone answers.",
          object({ "question" => STRING,
                   "options" => { "type" => "array", "items" => STRING,
                                  "description" => "Optional short list of suggested answers." } }, ["question"])
        ],
        "post_message" => [
          "Post a progress update to the conversation channel. Rate limited; use it for milestones, not " \
          "for every step.",
          object({ "text" => STRING }, ["text"])
        ],
        "load_skill" => [
          "Load one of the available skills by name and return its full contents. Load a skill before " \
          "relying on the procedures it describes.",
          object({ "name" => STRING }, ["name"])
        ],
        "read_more" => [
          "Read the next page of a large tool result that was truncated. Pass the ref from the truncated " \
          "output.",
          object({ "ref" => STRING, "offset" => { "type" => "integer", "minimum" => 0 } }, ["ref"])
        ],
        "remember" => [
          "Store a short note in the agent's memory under a key so later runs can recall it. Every write " \
          "is audited.",
          object({ "key" => STRING, "value" => STRING }, %w[key value])
        ],
        "recall" => [
          "Retrieve a note previously stored with remember. Returns nothing when the key is unknown.",
          object({ "key" => STRING }, ["key"])
        ],
        "report_findings" => [
          "Record what you have found so far: a summary, a status, your hypotheses (each with an integer " \
          "confidence 0-100, open, confirmed or ruled_out, and its evidence), the root cause once you have " \
          "one, impact, a timeline and action items. Call it early and again whenever you learn something; " \
          "each call replaces the previous findings in full (earlier versions are kept), so always send " \
          "everything you still believe. People watch these findings live, and the investigation write-up " \
          "is filled from them.",
          Findings::SCHEMA
        ],
        "spawn_subagent" => [
          "Delegate a self-contained task to a subagent. The subagent gets a fresh context, a share of your " \
          "remaining budget, and only tools you also have; it returns a structured answer, not its transcript. " \
          "With wait: false the call returns a handle at once, so several subagents can run in parallel; " \
          "collect their answers with await_subagents.",
          object({ "agent" => { "type" => "string", "description" => "Name of an allowed subagent." },
                   "task" => { "type" => "string", "description" => "Complete, self-contained instructions." },
                   "context" => { "type" => "object", "description" => "Facts the subagent needs, as JSON." },
                   "budget_usd" => { "type" => "number", "minimum" => 0,
                                     "description" => "Most the subagent may spend; capped by your share." },
                   "wait" => { "type" => "boolean", "default" => true,
                               "description" => "Wait for the answer (default), or return a handle at once." } },
                 %w[agent task])
        ],
        "await_subagents" => [
          "Wait for subagents started with wait: false and return their answers. Without run_ids it waits " \
          "for every subagent whose answer you have not collected yet.",
          object({ "run_ids" => { "type" => "array", "items" => STRING,
                                  "description" => "Handles from spawn_subagent; default all uncollected." } }, [])
        ],
        "finish" => [
          "End the run with a structured outcome. Call this exactly once when the task is complete, " \
          "cannot be completed, or needs a human to take over.",
          object({ "status" => { "type" => "string", "enum" => %w[succeeded failed needs_human] },
                   "summary" => { "type" => "string", "description" => "What was found and concluded." },
                   "actions_taken" => { "type" => "array", "items" => STRING,
                                        "description" => "Every side effect performed, one per entry." } },
                 %w[status summary])
        ]
      }.freeze, T::Hash[String, [String, T::Hash[String, T.untyped]]])

      NAMES = T.let(DEFINITIONS.keys.freeze, T::Array[String])

      SUBAGENT_TOOLS = %w[spawn_subagent await_subagents].freeze
      REPORT_FINDINGS = "report_findings"

      # Schemas for the requested builtins. `finish` is always present; `spawn_subagent` and
      # `await_subagents` exactly when subagents are enabled, with the agent name an enum of
      # `allowed` when that list is not empty; `report_findings` also when the agent files
      # investigation write-ups (`writeup`), which are filled from the findings.
      sig do
        params(names: T::Array[String], subagents_enabled: T::Boolean, allowed: T::Array[String],
               writeup: T::Boolean).returns(T::Array[Contracts::ToolSchema])
      end
      def self.schemas(names, subagents_enabled:, allowed: [], writeup: false)
        names |= [REPORT_FINDINGS] if writeup
        selected = (names | ["finish"]) & NAMES
        selected = subagents_enabled ? selected | SUBAGENT_TOOLS : selected - SUBAGENT_TOOLS
        selected.map do |name|
          description, schema = DEFINITIONS.fetch(name)
          schema = with_agent_enum(schema, allowed) if name == "spawn_subagent" && allowed.any?
          Contracts::ToolSchema.new(name: name, description: description, input_schema: schema, source: "builtin")
        end
      end

      sig { params(schema: T::Hash[String, T.untyped], allowed: T::Array[String]).returns(T::Hash[String, T.untyped]) }
      def self.with_agent_enum(schema, allowed)
        agent = schema.fetch("properties").fetch("agent").merge("enum" => allowed)
        schema.merge("properties" => schema.fetch("properties").merge("agent" => agent))
      end
    end
  end
end
