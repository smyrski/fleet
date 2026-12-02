# typed: strict
# frozen_string_literal: true

require "json"
require "open3"
require "sorbet-runtime"

module Fleet
  module Controller
    # Derives MCP tool schemas from agent scripts by shelling out to the language SDKs
    # (design §9.4, ADR-0003). Both commands print a JSON array of
    # `{"name": "...", "description": "...", "input_schema": {...}}` objects on stdout and
    # exit non-zero with the reason on stderr when a signature cannot be converted.
    #
    #   .py  python3 -m fleet.introspect <path>
    #   .rb  ruby -r fleet/sdk -e 'puts Fleet::SDK.introspect(ARGV[0])' <path>
    #
    # Specs stub this class; nothing else in the controller touches a subprocess.
    class ScriptIntrospector
      extend T::Sig

      class Error < StandardError; end

      class ScriptTool < T::Struct
        const :name, String
        const :description, String
        const :input_schema, T::Hash[String, T.untyped]
      end

      RUBY_SNIPPET = "puts Fleet::SDK.introspect(ARGV[0])"
      REPO_ROOT = T.let(File.expand_path("../../..", __dir__), String)

      sig { params(repo_root: String).void }
      def initialize(repo_root: REPO_ROOT)
        @repo_root = repo_root
      end

      sig { params(path: String).returns(T::Array[String]) }
      def command_for(path)
        case File.extname(path)
        when ".py" then ["python3", "-m", "fleet.introspect", path]
        when ".rb" then ["ruby", "-r", "fleet/sdk", "-e", RUBY_SNIPPET, path]
        else raise Error, "#{path}: unsupported script type (expected .py or .rb)"
        end
      end

      # Environment that lets the SDKs resolve from a platform checkout; harmless elsewhere.
      sig { returns(T::Hash[String, String]) }
      def env
        {
          "PYTHONPATH" => [File.join(@repo_root, "sdk", "python"), ENV.fetch("PYTHONPATH", nil)].compact.join(":"),
          "RUBYLIB" => [File.join(@repo_root, "lib"), ENV.fetch("RUBYLIB", nil)].compact.join(":")
        }
      end

      sig { params(path: String).returns(T::Array[ScriptTool]) }
      def introspect(path)
        cmd = command_for(path)
        out, err, status = T.unsafe(Open3).capture3(env, *cmd)
        raise Error, "#{path}: introspection failed (exit #{status.exitstatus}): #{err.strip}" unless status.success?

        parse(path, out)
      end

      sig { params(path: String, out: String).returns(T::Array[ScriptTool]) }
      def parse(path, out)
        data = JSON.parse(out)
        raise Error, "#{path}: introspector did not return a JSON array" unless data.is_a?(Array)

        data.map do |t|
          unless t.is_a?(Hash) && t["name"].is_a?(String) && t["input_schema"].is_a?(Hash)
            raise Error, "#{path}: introspector entry missing name or input_schema: #{t.inspect}"
          end

          ScriptTool.new(name: t["name"], description: t["description"].to_s, input_schema: t["input_schema"])
        end
      rescue JSON::ParserError => e
        raise Error, "#{path}: introspector output is not JSON: #{e.message}"
      end
    end
  end
end
