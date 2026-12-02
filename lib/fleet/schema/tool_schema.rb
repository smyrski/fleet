# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/schema/agent_schema"

module Fleet
  module Schema
    # JSON Schema (draft-06) for `apiVersion: fleet/v1, kind: Tool` catalog entries
    # (design §9.2). Each tool carries an `input_schema` so the controller can build the
    # model-facing ToolSchema at bundle build without starting the MCP server.
    module ToolSchema
      extend T::Sig

      KIND = "Tool"
      RISKS = %w[read write destructive].freeze
      TRANSPORTS = %w[stdio streamable].freeze
      TOOL_NAME_PATTERN = "^[a-z][a-z0-9_]*$"

      TOOL_ENTRY = T.let({
        **AgentSchema::OBJ,
        "required" => ["risk"],
        "properties" => {
          "risk" => AgentSchema.enum(RISKS),
          "idempotent" => AgentSchema::BOOLEAN,
          "default_requires_approval" => AgentSchema::BOOLEAN,
          "timeout" => AgentSchema::DURATION,
          "max_output" => AgentSchema::BYTES,
          "description" => AgentSchema::STRING,
          "input_schema" => AgentSchema::ANY_OBJECT
        }
      }.freeze, T::Hash[String, T.untyped])

      CONTRACT = T.let({
        **AgentSchema::OBJ,
        "properties" => {
          "delta" => AgentSchema::ANY_OBJECT,
          "requires" => AgentSchema::ANY_OBJECT,
          "effects" => AgentSchema::STRING_LIST,
          "forwards" => AgentSchema::ANY_OBJECT,
          "arguments" => AgentSchema::ANY_OBJECT
        }
      }.freeze, T::Hash[String, T.untyped])

      CREDENTIAL = T.let({
        **AgentSchema::OBJ,
        "required" => %w[engine inject],
        "properties" => { "engine" => AgentSchema.enum(AgentSchema::CREDENTIAL_ENGINES),
                          "inject" => AgentSchema::STRING,
                          # An agent may leave it unbound (a Prometheus without auth).
                          "optional" => AgentSchema::BOOLEAN }
      }.freeze, T::Hash[String, T.untyped])

      # `transport` defaults to streamable and `url` to the platform MCP host
      # (<base>/<name>); `command` is the stdio fallback for local development.
      SPEC = T.let({
        **AgentSchema::OBJ,
        "required" => %w[tools],
        "properties" => {
          "transport" => AgentSchema.enum(TRANSPORTS),
          "command" => AgentSchema::STRING_LIST,
          "url" => { "type" => "string", "pattern" => "^https?://" },
          "env" => AgentSchema::STRING_MAP,
          "credentials" => { "type" => "array", "items" => CREDENTIAL },
          "tools" => { "type" => "object", "minProperties" => 1,
                       "propertyNames" => { "pattern" => TOOL_NAME_PATTERN },
                       "additionalProperties" => TOOL_ENTRY },
          "constraints_schema" => { "type" => "object",
                                    "additionalProperties" => AgentSchema::ANY_OBJECT },
          "contracts" => { "type" => "object", "additionalProperties" => CONTRACT }
        }
      }.freeze, T::Hash[String, T.untyped])

      SCHEMA = T.let({
        "$schema" => "http://json-schema.org/draft-06/schema#",
        "$id" => "https://fleet.dev/schemas/fleet-v1/tool.schema.json",
        "title" => "Fleet Tool catalog entry (fleet/v1)",
        **AgentSchema::OBJ,
        "required" => %w[apiVersion kind metadata spec],
        "properties" => {
          "apiVersion" => AgentSchema.enum([AgentSchema::API_VERSION]),
          "kind" => AgentSchema.enum([KIND]),
          "metadata" => { **AgentSchema::OBJ, "required" => ["name"],
                                              "properties" => { "name" => AgentSchema::NAME, "owners" => AgentSchema::STRING_LIST,
                                                                "description" => AgentSchema::STRING } },
          "spec" => SPEC
        }
      }.freeze, T::Hash[String, T.untyped])

      sig { params(data: T.untyped).returns(T::Array[SchemaError]) }
      def self.validate(data)
        errors = Validation.errors(SCHEMA, data)
        return errors unless data.is_a?(Hash)

        spec = data["spec"]
        return errors unless spec.is_a?(Hash)

        if spec["transport"] == "stdio" && !spec["command"].is_a?(Array)
          errors << SchemaError.new(path: "#/spec/command", message: "stdio transport requires command")
        end
        errors
      end
    end
  end
end
