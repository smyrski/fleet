# typed: strict
# frozen_string_literal: true

require "fileutils"
require "json"
require "logger"
require "rbconfig"
require "sorbet-runtime"
require "mcp"
require "fleet/contracts"
require "fleet/version"
require "fleet/sdk/tool"
require "fleet/mcp/http_host"
require "fleet/sandbox/bundle"
require "fleet/sandbox/credentials"
require "fleet/sandbox/subprocess"

module Fleet
  module Sandbox
    # The agent-local `scripts` MCP server (design §9.4, ADR-0003). Every script the plan
    # declares is introspected through its language SDK at startup and exposed as an MCP
    # tool named exactly `<script name>` (the model sees `scripts__<name>`, the prefix is
    # the client-side naming convention). A call runs the SDK runner in a subprocess with
    # the declared timeout, JSON in and out, and the credentials the script declares
    # rendered into its environment (design §10). Transport-agnostic: `server` is a plain
    # MCP::Server that the sandbox worker hosts over streamable HTTP on 127.0.0.1:18790/mcp
    # (bin/fleet-scripts-server) or stdio for local development.
    class ScriptsServer
      extend T::Sig

      class Error < StandardError; end

      DEFAULT_PORT = 18_790
      DEFAULT_TIMEOUT = 60.0
      INTROSPECT_TIMEOUT = 30.0
      SCRATCH = "/tmp/fleet/scripts"
      RUBY_LIB = T.let(File.expand_path("../..", __dir__), String)
      PYTHON_SDK = T.let(File.expand_path("../../../sdk/python", __dir__), String)
      PASSTHROUGH_ENV = %w[PATH GEM_HOME GEM_PATH FLEET_PYTHON_SDK PYTHONPATH].freeze

      # One introspected script: what the SDK reported plus how to run it.
      class Entry < T::Struct
        const :script, Bundle::Script
        const :description, String
        const :input_schema, T::Hash[String, T.untyped]
        const :timeout, Float
        const :credentials, T::Array[String]
      end

      sig { returns(T::Array[Entry]) }
      attr_reader :entries

      sig do
        params(bundle: Bundle, credentials: T.nilable(Credentials), logger: Logger, env: T::Hash[String, String],
               scratch_dir: String).void
      end
      def initialize(bundle:, credentials: nil, logger: Logger.new($stderr), env: ENV.to_h, scratch_dir: SCRATCH)
        @bundle = bundle
        @credentials = credentials
        @logger = logger
        @env = env
        @scratch_dir = scratch_dir
        @entries = T.let(bundle.scripts.map { |script| introspect(script) }, T::Array[Entry])
      end

      # Builds the server from a bundle directory, rendering credentials when Vault is configured.
      sig { params(bundle_dir: String, env: T::Hash[String, String], logger: Logger).returns(ScriptsServer) }
      def self.from_bundle(bundle_dir, env: ENV.to_h, logger: Logger.new($stderr))
        bundle = Bundle.load(bundle_dir, plan_json: env["FLEET_PLAN_JSON"])
        credentials = env.key?("VAULT_ADDR") ? Credentials.from_env(env: env) : nil
        new(bundle: bundle, credentials: credentials, logger: logger, env: env)
      end

      sig { returns(::MCP::Server) }
      def server
        tools = @entries.map { |entry| define_tool(entry) }
        ::MCP::Server.new(name: Bundle::SCRIPTS_SERVER, version: Fleet::VERSION, tools: tools)
      end

      sig { params(host: String, port: Integer).returns(Fleet::MCP::HttpHost) }
      def http_host(host: "127.0.0.1", port: DEFAULT_PORT)
        Fleet::MCP::HttpHost.new(server, host: host, port: port, logger: @logger)
      end

      # Runs one script and returns the MCP response (errors are tool errors, not protocol errors).
      sig { params(entry: Entry, arguments: T::Hash[String, T.untyped]).returns(::MCP::Tool::Response) }
      def call(entry, arguments)
        env = subprocess_env.merge(credential_env(entry))
        options = Subprocess::Options.new(env: env, stdin: JSON.generate(arguments), timeout: entry.timeout,
                                          chdir: scratch_dir!)
        result = Subprocess.run(run_argv(entry.script), options)
        response_for(entry, result)
      rescue Credentials::Error, Bundle::Error => e
        error_response("#{entry.script.name}: #{e.message}")
      end

      private

      sig { params(entry: Entry).returns(T.class_of(::MCP::Tool)) }
      def define_tool(entry)
        scripts = self
        schema = entry.input_schema
        ::MCP::Tool.define(name: entry.script.name, description: entry.description,
                           input_schema: { properties: schema["properties"] || {},
                                           required: schema["required"] || [] }) do |**arguments|
          scripts.call(entry, arguments.except(:server_context).transform_keys(&:to_s))
        end
      end

      sig { params(entry: Entry, result: Subprocess::Result).returns(::MCP::Tool::Response) }
      def response_for(entry, result)
        name = entry.script.name
        return error_response("#{name}: timed out after #{entry.timeout}s") if result.timed_out

        payload = parse_json(result.stdout)
        if payload.is_a?(Hash) && payload.key?("error")
          error_response("#{name}: #{payload['error']}")
        elsif result.success? && !payload.nil?
          text = payload.is_a?(String) ? payload : JSON.generate(payload)
          ::MCP::Tool::Response.new([{ type: "text", text: text }])
        else
          @logger.warn("script #{name} exit=#{result.exit_code} stderr=#{result.stderr.lines.last.to_s.strip}")
          error_response("#{name}: exited #{result.exit_code.inspect} without a JSON result")
        end
      end

      sig { params(text: String).returns(T.untyped) }
      def parse_json(text)
        return nil if text.strip.empty?

        JSON.parse(text)
      rescue JSON::ParserError
        nil
      end

      sig { params(message: String).returns(::MCP::Tool::Response) }
      def error_response(message)
        ::MCP::Tool::Response.new([{ type: "text", text: message }], error: true)
      end

      sig { params(entry: Entry).returns(T::Hash[String, String]) }
      def credential_env(entry)
        return {} if entry.credentials.empty?

        credentials = @credentials
        if credentials.nil?
          raise Credentials::Error, "needs credentials #{entry.credentials.join(', ')} but Vault is not configured"
        end

        credentials.env_for(@bundle.credential_specs(entry.credentials))
      end

      # ---- introspection ------------------------------------------------------------------

      sig { params(script: Bundle::Script).returns(Entry) }
      def introspect(script)
        manifest = introspect_manifest(script)
        entry = manifest.find { |m| m.is_a?(Hash) && m["name"] == script.name }
        raise Error, "#{script.path} defines no tool named #{script.name}" if entry.nil?

        Entry.new(script: script, description: entry["description"].to_s, input_schema: entry["input_schema"] || {},
                  timeout: timeout_for(entry["timeout"], @bundle.script_tool(script.name)),
                  credentials: Array(entry["credentials"]).map(&:to_s))
      end

      sig { params(script: Bundle::Script).returns(T::Array[T.untyped]) }
      def introspect_manifest(script)
        options = Subprocess::Options.new(env: subprocess_env, timeout: INTROSPECT_TIMEOUT, chdir: scratch_dir!)
        result = Subprocess.run(introspect_argv(script), options)
        manifest = parse_json(result.stdout)
        return manifest if result.success? && manifest.is_a?(Array)

        detail = manifest.is_a?(Hash) ? manifest["error"] : result.stderr.lines.last.to_s.strip
        raise Error, "introspection of #{script.path} failed: #{detail}"
      end

      sig { params(declared: T.untyped, planned: T.nilable(Fleet::Contracts::ToolSchema)).returns(Float) }
      def timeout_for(declared, planned)
        return Fleet::Tool.parse_duration(declared) if declared.is_a?(String)
        return planned.timeout_seconds.to_f unless planned.nil?

        DEFAULT_TIMEOUT
      end

      # ---- commands -----------------------------------------------------------------------

      sig { params(script: Bundle::Script).returns(T::Array[String]) }
      def introspect_argv(script)
        if script.language == "python"
          [python, "-P", "-s", "-m", "fleet.introspect", script.path]
        else
          [RbConfig.ruby, "-I", RUBY_LIB, "-r", "fleet/sdk", "-e", "puts Fleet::SDK.introspect(ARGV[0])", script.path]
        end
      end

      sig { params(script: Bundle::Script).returns(T::Array[String]) }
      def run_argv(script)
        if script.language == "python"
          [python, "-P", "-s", "-m", "fleet.run", script.path, script.name]
        else
          [RbConfig.ruby, "-I", RUBY_LIB, "-r", "fleet/sdk", "-e", "exit Fleet::SDK.run_cli(ARGV)", script.path,
           script.name]
        end
      end

      sig { returns(String) }
      def python
        @env.fetch("FLEET_PYTHON", "python3")
      end

      sig { returns(T::Hash[String, String]) }
      def subprocess_env
        env = @env.slice(*PASSTHROUGH_ENV)
        env["PATH"] ||= "/usr/local/bin:/usr/bin:/bin"
        sdk = env["FLEET_PYTHON_SDK"] || PYTHON_SDK
        env["PYTHONPATH"] = [sdk, env["PYTHONPATH"]].compact.join(File::PATH_SEPARATOR)
        env.merge("HOME" => @scratch_dir, "TMPDIR" => @scratch_dir, "LANG" => "C.UTF-8",
                  "PYTHONDONTWRITEBYTECODE" => "1")
      end

      sig { returns(String) }
      def scratch_dir!
        FileUtils.mkdir_p(@scratch_dir)
        @scratch_dir
      end
    end
  end
end
