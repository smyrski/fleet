# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/schema/units"
require "fleet/schema/validation"

module Fleet
  module Schema
    # JSON Schema (draft-06) for `apiVersion: fleet/v1, kind: Agent` (design §5.3).
    # The Ruby hash is the source of truth; schemas/agent.schema.json is exported from it.
    module AgentSchema # rubocop:disable Metrics/ModuleLength
      extend T::Sig

      API_VERSION = "fleet/v1"
      KIND = "Agent"

      NAME_PATTERN = "^[a-z0-9]([a-z0-9-]*[a-z0-9])?$"
      TRIGGER_TYPES = %w[alertmanager grafana pagerduty slack github schedule database queue api].freeze
      BUILTINS = %w[ask_human post_message load_skill read_more remember recall report_findings spawn_subagent
                    await_subagents finish].freeze
      CREDENTIAL_ENGINES = %w[kubernetes aws database kv github pki].freeze

      # Fields each trigger type must carry, checked in Ruby so the error names the field.
      TRIGGER_REQUIRED = T.let({
        "alertmanager" => [], "grafana" => [], "slack" => ["mention"], "github" => ["events"],
        "schedule" => ["cron"], "database" => %w[credential target query cursor interval], "queue" => ["queue"],
        "api" => [], "pagerduty" => []
      }.freeze, T::Hash[String, T::Array[String]])

      # Shared fragments. `OBJ` is splatted into every closed object schema.
      OBJ = T.let({ "type" => "object", "additionalProperties" => false }.freeze, T::Hash[String, T.untyped])
      STRING = T.let({ "type" => "string" }.freeze, T::Hash[String, T.untyped])
      BOOLEAN = T.let({ "type" => "boolean" }.freeze, T::Hash[String, T.untyped])
      STRING_LIST = T.let({ "type" => "array", "items" => STRING }.freeze, T::Hash[String, T.untyped])
      STRING_MAP = T.let({ "type" => "object", "additionalProperties" => STRING }.freeze, T::Hash[String, T.untyped])
      ANY_OBJECT = T.let({ "type" => "object" }.freeze, T::Hash[String, T.untyped])
      DURATION = T.let({ "type" => "string", "pattern" => Units::DURATION_PATTERN }.freeze, T::Hash[String, T.untyped])
      BYTES = T.let({ "type" => "string", "pattern" => Units::BYTES_PATTERN }.freeze, T::Hash[String, T.untyped])
      POSITIVE_INT = T.let({ "type" => "integer", "minimum" => 1 }.freeze, T::Hash[String, T.untyped])
      NAME = T.let({ "type" => "string", "pattern" => NAME_PATTERN }.freeze, T::Hash[String, T.untyped])
      TEMPERATURE = T.let({ "type" => "number", "minimum" => 0, "maximum" => 2 }.freeze, T::Hash[String, T.untyped])

      sig { params(values: T::Array[String]).returns(T::Hash[String, T.untyped]) }
      def self.enum(values)
        { "type" => "string", "enum" => values }
      end

      PERCENT = T.let({ "type" => "integer", "minimum" => 0, "maximum" => 100 }.freeze, T::Hash[String, T.untyped])
      # `metadata.canary` (design §6 "Rollout"): Registry::RolloutSpec documents each key.
      CANARY = T.let({
        **OBJ,
        "properties" => {
          "percent" => { "type" => "integer", "minimum" => 1, "maximum" => 99 },
          "duration" => DURATION,
          "min_runs" => POSITIVE_INT,
          "max_failure_rate_increase_pct" => PERCENT,
          "max_cost_increase_pct" => { "type" => "integer", "minimum" => 0 },
          "max_denial_rate_increase_pct" => PERCENT,
          "require_eval" => BOOLEAN,
          "auto" => BOOLEAN
        }
      }.freeze, T::Hash[String, T.untyped])

      TRIGGER = T.let({
        **OBJ,
        "required" => ["type"],
        "properties" => {
          "type" => enum(TRIGGER_TYPES),
          "match" => ANY_OBJECT,
          "dedupe_key" => STRING,
          "on_resolve" => enum(%w[signal ignore]),
          "concurrency" => { **OBJ, "properties" => { "policy" => enum(%w[dedupe queue parallel reject]),
                                                      "max_parallel" => POSITIVE_INT } },
          "mention" => STRING,
          "channels" => STRING_LIST,
          "events" => STRING_LIST,
          "cron" => STRING,
          "timezone" => STRING,
          "input" => ANY_OBJECT,
          "credential" => STRING,
          "target" => STRING,
          "query" => STRING,
          "cursor" => { **OBJ, "required" => ["column"],
                               "properties" => { "column" => STRING, "initial" => STRING } },
          "interval" => DURATION,
          "mode" => enum(%w[per_row batch condition]),
          "cooldown" => DURATION,
          "provider" => enum(%w[sqs]),
          "queue" => STRING,
          "format" => enum(%w[json text]),
          "batch_size" => POSITIVE_INT,
          "visibility_timeout" => DURATION,
          "allowed_callers" => STRING_LIST,
          "event_types" => STRING_LIST,
          "services" => STRING_LIST,
          "urgencies" => STRING_LIST
        }
      }.freeze, T::Hash[String, T.untyped])

      MCP_TOOL = T.let({
        **OBJ,
        "required" => ["ref"],
        "properties" => {
          "ref" => NAME,
          "allow" => STRING_LIST,
          "constraints" => { "type" => "object", "additionalProperties" => ANY_OBJECT },
          "require_approval" => STRING_LIST,
          "policy_exceptions" => STRING_LIST,
          # Names of declared credentials (design §9.2): a list binds every tool; `read` and
          # `write` bind a platform tool service's read tools and its write and destructive
          # tools separately (ADR-0011).
          "credentials" => {
            "anyOf" => [
              { "type" => "array", "items" => NAME },
              { **OBJ, "required" => ["read"],
                       "properties" => { "read" => { "type" => "array", "items" => NAME },
                                         "write" => { "type" => "array", "items" => NAME } } }
            ]
          }
        }
      }.freeze, T::Hash[String, T.untyped])

      CLI = T.let({
        **OBJ,
        "properties" => {
          # The shell's text tools (Contracts::ShellCommands; the validator names the ones it
          # refuses). The shell never receives credentials (ADR-0011).
          "commands" => STRING_LIST,
          "policy" => { **OBJ, "properties" => { "allow" => STRING_LIST, "require_approval" => STRING_LIST,
                                                 "deny" => STRING_LIST } }
        }
      }.freeze, T::Hash[String, T.untyped])

      SCRIPT = T.let({
        **OBJ,
        "required" => ["path"],
        "properties" => {
          "path" => { "type" => "string", "pattern" => "^scripts/[A-Za-z0-9_./-]+\\.(py|rb)$" },
          "timeout" => DURATION,
          "credentials" => STRING_LIST
        }
      }.freeze, T::Hash[String, T.untyped])

      TOOLS = T.let({
        **OBJ,
        "properties" => {
          "mcp" => { "type" => "array", "items" => MCP_TOOL },
          "cli" => CLI,
          "scripts" => { "type" => "array", "items" => SCRIPT },
          "builtins" => { "type" => "array", "items" => enum(BUILTINS), "uniqueItems" => true }
        }
      }.freeze, T::Hash[String, T.untyped])

      CREDENTIAL = T.let({
        **OBJ,
        "required" => %w[name engine],
        "properties" => {
          "name" => NAME,
          "engine" => enum(CREDENTIAL_ENGINES),
          "role" => STRING,
          "path" => STRING,
          "ttl" => DURATION,
          "require_approval" => BOOLEAN,
          "target" => STRING,
          "region" => STRING,
          "namespace" => { "type" => "string", "pattern" => NAME_PATTERN, "maxLength" => 63 },
          "cluster" => { "type" => "string", "pattern" => NAME_PATTERN, "maxLength" => 63 },
          "repos" => STRING_LIST,
          "permissions" => STRING_MAP,
          "inject" => STRING_MAP
        }
      }.freeze, T::Hash[String, T.untyped])

      SANDBOX = T.let({
        **OBJ,
        "properties" => {
          "resources" => { **OBJ, "properties" => { "cpu" => STRING, "memory" => BYTES, "scratch" => BYTES } },
          "egress" => { **OBJ, "properties" => { "allow" => STRING_LIST } },
          "lifetime" => enum(%w[per_run per_step]),
          "isolation" => enum(%w[strong standard])
        }
      }.freeze, T::Hash[String, T.untyped])

      BUDGET = T.let({
        **OBJ,
        "required" => %w[max_usd max_turns max_tool_calls max_wallclock],
        "properties" => {
          "max_usd" => { "type" => "number", "minimum" => 0.01 },
          "max_turns" => POSITIVE_INT,
          "max_tool_calls" => POSITIVE_INT,
          "max_wallclock" => DURATION,
          "on_exhausted" => enum(%w[summarize_and_stop stop downgrade_model])
        }
      }.freeze, T::Hash[String, T.untyped])

      MODEL = T.let({
        **OBJ,
        "required" => ["primary"],
        "properties" => {
          "primary" => STRING,
          "fallbacks" => STRING_LIST,
          "params" => { **OBJ, "properties" => { "temperature" => TEMPERATURE, "max_output_tokens" => POSITIVE_INT } },
          "routing" => { **OBJ, "properties" => { "cheap_turns_after" => POSITIVE_INT, "cheap_model" => STRING } }
        }
      }.freeze, T::Hash[String, T.untyped])

      SUBAGENTS = T.let({
        **OBJ,
        "properties" => {
          "enabled" => BOOLEAN, "max_depth" => POSITIVE_INT, "max_concurrent" => POSITIVE_INT,
          "max_total" => POSITIVE_INT, "allowed" => STRING_LIST,
          "budget_share" => { "type" => "number", "minimum" => 0, "maximum" => 1 }, "verbose" => BOOLEAN
        }
      }.freeze, T::Hash[String, T.untyped])

      POLICY = T.let({
        **OBJ,
        "properties" => {
          "enforcement" => enum(%w[enforce observe]), "principal" => enum(%w[trigger team]),
          "audience" => { "type" => "object", "additionalProperties" => STRING_LIST },
          "sanitizers" => STRING_LIST, "authorities" => STRING_LIST, "subagent_returns" => STRING_LIST
        }
      }.freeze, T::Hash[String, T.untyped])

      SPEC = T.let({
        **OBJ,
        "required" => %w[instructions model budget],
        "properties" => {
          "instructions" => { "type" => "string", "pattern" => "\\.md$" },
          "skills" => { "type" => "array",
                        "items" => { "anyOf" => [{ "type" => "string", "pattern" => "\\.md$" },
                                                 { **OBJ, "required" => ["shared"],
                                                          "properties" => { "shared" => NAME } }] } },
          "model" => MODEL,
          "triggers" => { "type" => "array", "items" => TRIGGER },
          "tools" => TOOLS,
          "credentials" => { "type" => "array", "items" => CREDENTIAL },
          "sandbox" => SANDBOX,
          "budget" => BUDGET,
          "quotas" => { **OBJ, "properties" => { "daily_usd" => { "type" => "number", "minimum" => 0 },
                                                 "monthly_usd" => { "type" => "number", "minimum" => 0 } } },
          "subagents" => SUBAGENTS,
          "approvals" => { **OBJ, "properties" => { "approvers" => STRING_LIST, "channel" => STRING,
                                                    "timeout" => DURATION, "on_timeout" => enum(%w[deny approve]) } },
          "policy" => POLICY,
          "output" => { **OBJ, "properties" => {
            "slack" => { **OBJ, "properties" => { "channel" => { "type" => "string", "pattern" => "^#" },
                                                  "thread_per_run" => BOOLEAN } },
            "retain_transcript" => DURATION
          } },
          "memory" => { **OBJ,
            "properties" => { "scope" => enum(%w[none agent team]), "max_entries" => POSITIVE_INT } }
        }
      }.freeze, T::Hash[String, T.untyped])

      SCHEMA = T.let({
        "$schema" => "http://json-schema.org/draft-06/schema#",
        "$id" => "https://fleet.dev/schemas/fleet-v1/agent.schema.json",
        "title" => "Fleet Agent (fleet/v1)",
        **OBJ,
        "required" => %w[apiVersion kind metadata spec],
        "properties" => {
          "apiVersion" => enum([API_VERSION]),
          "kind" => enum([KIND]),
          "metadata" => { **OBJ, "required" => %w[name team],
                                 "properties" => { "name" => NAME, "team" => NAME, "owners" => STRING_LIST,
                                                   "description" => STRING, "rollout" => enum(%w[replace canary]),
                                                   "canary" => CANARY } },
          "spec" => SPEC
        }
      }.freeze, T::Hash[String, T.untyped])

      # Dollar amounts parsed into integer micro-USD (Fleet::Money): at most six decimals.
      MONEY_FIELDS = T.let([%w[budget max_usd], %w[quotas daily_usd], %w[quotas monthly_usd]].freeze,
                           T::Array[[String, String]])

      # Schema validation plus the checks JSON Schema draft-06 cannot express: the
      # per-trigger-type required fields (only as an opaque anyOf) and the exact decimal
      # precision of dollar amounts (`multipleOf` is a float test).
      sig { params(data: T.untyped).returns(T::Array[SchemaError]) }
      def self.validate(data)
        errors = Validation.errors(SCHEMA, data)
        return errors unless data.is_a?(Hash)

        spec = data["spec"]
        return errors unless spec.is_a?(Hash)

        errors.concat(money_errors(spec))
        triggers = spec["triggers"]
        return errors unless triggers.is_a?(Array)

        triggers.each_with_index do |trigger, i|
          next unless trigger.is_a?(Hash)

          missing = (TRIGGER_REQUIRED[trigger["type"].to_s] || []) - trigger.keys
          next if missing.empty?

          errors << SchemaError.new(path: "#/spec/triggers/#{i}",
                                    message: "#{trigger['type']} trigger requires #{missing.join(', ')}")
        end
        errors
      end

      # Numeric dollar amounts that would not be a whole number of micro-USD. Non-numbers and
      # negative amounts are left to the schema's type and minimum errors.
      sig { params(spec: T::Hash[String, T.untyped]).returns(T::Array[SchemaError]) }
      def self.money_errors(spec)
        MONEY_FIELDS.filter_map do |section, field|
          value = spec[section].is_a?(Hash) ? spec[section][field] : nil
          next unless value.is_a?(Numeric) && !value.negative?

          message = Money.usd_error(value)
          message && SchemaError.new(path: "#/spec/#{section}/#{field}", message: message)
        end
      end
    end
  end
end
