# typed: strict
# frozen_string_literal: true

require "json"
require "sorbet-runtime"
require "fleet/findings/validator"
require "fleet/findings/writeup"

module Fleet
  # What an investigating agent has learned so far, reported through the `report_findings`
  # built-in (design §9.5) and shown live on the run page (§17): a summary and status,
  # hypotheses with integer-percent confidence and the evidence for each, the root cause,
  # impact, a timeline and action items. Each report replaces the run's current findings;
  # the registry keeps every version. The same fields fill an investigation write-up
  # (`notion__create_writeup`, §9.7), so the agent does not restate them.
  #
  # Pure functions over JSON-shaped hashes: the workflow validates a call with them (so
  # they must stay deterministic) and the UI and the write-up read the normalized form.
  module Findings
    extend T::Sig

    Doc = T.type_alias { T::Hash[String, T.untyped] }

    STATUSES = %w[investigating root_cause_identified mitigated resolved inconclusive].freeze
    HYPOTHESIS_STATUSES = %w[open confirmed ruled_out].freeze
    PRIORITIES = %w[p0 p1 p2 p3].freeze
    KINDS = %w[mitigation follow_up prevention].freeze
    ITEM_STATUSES = %w[open in_progress done].freeze

    MAX_TEXT = 4_000
    MAX_HYPOTHESES = 20
    MAX_EVIDENCE = 20
    MAX_TIMELINE = 50
    MAX_ACTION_ITEMS = 30
    # The normalized findings, as JSON, may not exceed this; they ride in workflow state.
    MAX_BYTES = 32_768

    # The model fed a malformed report; the message lists every problem.
    class Invalid < StandardError; end

    STRING = T.let({ "type" => "string" }.freeze, Doc)
    CONFIDENCE = T.let({ "type" => "integer", "minimum" => 0, "maximum" => 100,
                         "description" => "Integer percent, 0-100." }.freeze, Doc)
    EVIDENCE = T.let(
      { "type" => "array", "maxItems" => MAX_EVIDENCE,
        "items" => { "type" => "object", "additionalProperties" => false, "required" => ["detail"],
                     "properties" => {
                       "source" => { "type" => "string",
                                     "description" => "The tool call id the evidence came from, or where seen." },
                       "detail" => { "type" => "string", "description" => "The quoted line, value or observation." }
                     } } }.freeze, Doc
    )

    # The built-in's input schema (the model's view of the fields above).
    SCHEMA = T.let(
      {
        "type" => "object", "additionalProperties" => false, "required" => %w[summary status],
        "properties" => {
          "summary" => { "type" => "string", "description" => "Two or three sentences: what you know now." },
          "status" => { "type" => "string", "enum" => STATUSES },
          "hypotheses" => {
            "type" => "array", "maxItems" => MAX_HYPOTHESES,
            "items" => { "type" => "object", "additionalProperties" => false,
                         "required" => %w[statement confidence status],
                         "properties" => { "statement" => STRING, "confidence" => CONFIDENCE,
                                           "status" => { "type" => "string", "enum" => HYPOTHESIS_STATUSES },
                                           "evidence" => EVIDENCE } }
          },
          "root_cause" => {
            "type" => "object", "additionalProperties" => false, "required" => %w[statement confidence],
            "properties" => { "statement" => STRING, "confidence" => CONFIDENCE, "evidence" => EVIDENCE }
          },
          "impact" => { "type" => "string", "description" => "Who or what is affected, with numbers where known." },
          "timeline" => {
            "type" => "array", "maxItems" => MAX_TIMELINE,
            "items" => { "type" => "object", "additionalProperties" => false, "required" => ["event"],
                         "properties" => { "at" => { "type" => "string", "description" => "UTC timestamp." },
                                           "event" => STRING } }
          },
          "action_items" => {
            "type" => "array", "maxItems" => MAX_ACTION_ITEMS,
            "items" => { "type" => "object", "additionalProperties" => false, "required" => %w[title priority kind],
                         "properties" => { "title" => STRING, "detail" => STRING, "owner" => STRING,
                                           "priority" => { "type" => "string", "enum" => PRIORITIES },
                                           "kind" => { "type" => "string", "enum" => KINDS },
                                           "status" => { "type" => "string", "enum" => ITEM_STATUSES } } }
          }
        }
      }.freeze, Doc
    )

    # Validates a report and returns it normalized: string keys, every list present,
    # optional strings dropped when blank, defaults filled. Raises Invalid listing every
    # problem, so the model can fix them in one go.
    sig { params(raw: T.untyped).returns(Doc) }
    def self.normalize(raw)
      raise Invalid, "report_findings takes an object with summary and status" unless raw.is_a?(Hash)

      validator = Validator.new
      out = validator.report(raw.transform_keys(&:to_s))
      raise Invalid, validator.errors.join("; ") unless validator.errors.empty?

      size = JSON.generate(out).bytesize
      raise Invalid, "findings are #{size} bytes as JSON; keep them under #{MAX_BYTES}" if size > MAX_BYTES

      out
    end

    # The investigation write-up sections these findings fill (Writeup.fields).
    sig { params(findings: Doc).returns(Doc) }
    def self.writeup_fields(findings) = Writeup.fields(findings)

    # create_writeup's arguments with the sections the model left out filled (Writeup.fill).
    sig { params(arguments: Doc, findings: Doc).returns(Doc) }
    def self.fill_writeup(arguments, findings) = Writeup.fill(arguments, findings)

    # The investigation write-up tool (design §9.7).
    WRITEUP_TOOL = "notion__create_writeup"

    # A call's arguments as sent: the write-up tool's left-out sections filled from the
    # run's latest findings (nil: none reported); any other call unchanged.
    sig { params(tool: String, arguments: Doc, findings: T.nilable(Doc)).returns(Doc) }
    def self.for_tool(tool, arguments, findings)
      tool == WRITEUP_TOOL && findings ? Writeup.fill(arguments, findings) : arguments
    end

    sig { params(root: Doc, status: String).returns(String) }
    def self.root_cause_line(root, status) = Writeup.root_cause_line(root, status)

    # One line for lists: the root cause when there is one, else the summary.
    sig { params(findings: Doc).returns(String) }
    def self.headline(findings)
      root = findings["root_cause"]
      return "#{root['statement']} (#{root['confidence']}%)" if root

      findings["summary"].to_s
    end
  end
end
