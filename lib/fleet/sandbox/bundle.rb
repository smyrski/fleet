# typed: strict
# frozen_string_literal: true

require "json"
require "sorbet-runtime"
require "fleet/contracts"

module Fleet
  module Sandbox
    # An extracted agent bundle as the sandbox sees it: `manifest.json` (top-level "plan"
    # holding a serialized Fleet::Contracts::RunPlan, optionally "scripts": [{name, path}]),
    # `appa.toml`, `agent.md`, `skills/`, `scripts/`. Script paths default to
    # `scripts/<name>.py` or `scripts/<name>.rb` when the manifest does not list them.
    class Bundle
      extend T::Sig

      class Error < StandardError; end

      MANIFEST = "manifest.json"
      SCRIPTS_PREFIX = "scripts__"
      SCRIPTS_SERVER = "scripts"
      LANGUAGES = T.let({ ".py" => "python", ".rb" => "ruby" }.freeze, T::Hash[String, String])

      class Script < T::Struct
        const :name, String
        const :path, String
        const :language, String # python | ruby
      end

      sig { returns(String) }
      attr_reader :dir

      sig { returns(Fleet::Contracts::RunPlan) }
      attr_reader :plan

      sig { returns(T::Hash[String, T.untyped]) }
      attr_reader :manifest

      sig { params(dir: String, plan_json: T.nilable(String)).returns(Bundle) }
      def self.load(dir, plan_json: nil)
        path = File.join(dir, MANIFEST)
        raise Error, "bundle has no #{MANIFEST}: #{dir}" unless File.file?(path)

        manifest = JSON.parse(File.read(path))
        raise Error, "#{MANIFEST} must be a JSON object" unless manifest.is_a?(Hash)

        plan_hash = plan_json.nil? ? manifest["plan"] : JSON.parse(plan_json)
        raise Error, "#{MANIFEST} has no plan" unless plan_hash.is_a?(Hash)

        new(dir: dir, manifest: manifest, plan: Fleet::Contracts::RunPlan.from_hash(plan_hash))
      end

      sig { params(dir: String, manifest: T::Hash[String, T.untyped], plan: Fleet::Contracts::RunPlan).void }
      def initialize(dir:, manifest:, plan:)
        @dir = dir
        @manifest = manifest
        @plan = plan
      end

      # Tools the plan routes to the agent-local scripts server, resolved to files.
      sig { returns(T::Array[Script]) }
      def scripts
        declared = declared_script_paths
        @plan.tools.select { |t| t.source == "scripts" }.map do |tool|
          name = tool.name.delete_prefix(SCRIPTS_PREFIX)
          path = declared[name] || default_script_path(name)
          raise Error, "no script file for tool #{tool.name} (looked for scripts/#{name}.py or .rb)" if path.nil?

          language = LANGUAGES[File.extname(path)]
          raise Error, "unsupported script language for #{path}" if language.nil?

          Script.new(name: name, path: path, language: language)
        end
      end

      sig { params(name: String).returns(T.nilable(Fleet::Contracts::ToolSchema)) }
      def script_tool(name)
        @plan.tools.find { |t| t.source == "scripts" && t.name.delete_prefix(SCRIPTS_PREFIX) == name }
      end

      sig { params(names: T::Array[String]).returns(T::Array[Fleet::Contracts::CredentialSpec]) }
      def credential_specs(names)
        names.map do |name|
          spec = @plan.credentials.find { |c| c.name == name }
          raise Error, "credential #{name.inspect} is not declared by the plan" if spec.nil?

          spec
        end
      end

      sig { returns(String) }
      def appa_toml
        File.join(@dir, "appa.toml")
      end

      private

      sig { returns(T::Hash[String, String]) }
      def declared_script_paths
        entries = @manifest["scripts"]
        return {} unless entries.is_a?(Array)

        entries.each_with_object({}) do |entry, acc|
          next unless entry.is_a?(Hash) && entry["name"].is_a?(String) && entry["path"].is_a?(String)

          acc[entry["name"]] = File.expand_path(entry["path"], @dir)
        end
      end

      sig { params(name: String).returns(T.nilable(String)) }
      def default_script_path(name)
        LANGUAGES.keys.map { |ext| File.join(@dir, "scripts", "#{name}#{ext}") }.find { |p| File.file?(p) }
      end
    end
  end
end
