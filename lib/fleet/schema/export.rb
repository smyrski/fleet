# typed: strict
# frozen_string_literal: true

require "json"
require "sorbet-runtime"
require "fleet/schema/agent_schema"
require "fleet/schema/tool_schema"

module Fleet
  module Schema
    # Emits the Ruby schemas as JSON files under schemas/. `bin/export-schemas` writes them;
    # spec/fleet/schema/export_spec.rb fails when the files drift from the Ruby source.
    module Export
      extend T::Sig

      FILES = T.let({
        "agent.schema.json" => AgentSchema::SCHEMA,
        "tool.schema.json" => ToolSchema::SCHEMA
      }.freeze, T::Hash[String, T::Hash[String, T.untyped]])

      sig { params(schema: T::Hash[String, T.untyped]).returns(String) }
      def self.render(schema)
        "#{JSON.pretty_generate(schema)}\n"
      end

      sig { params(dir: String).returns(T::Array[String]) }
      def self.write(dir)
        FileUtils.mkdir_p(dir)
        FILES.map do |name, schema|
          path = File.join(dir, name)
          File.write(path, render(schema))
          path
        end
      end

      # Names of files under `dir` that are missing or differ from the Ruby schemas.
      sig { params(dir: String).returns(T::Array[String]) }
      def self.stale(dir)
        FILES.filter_map do |name, schema|
          path = File.join(dir, name)
          name unless File.file?(path) && File.read(path) == render(schema)
        end
      end
    end
  end
end
