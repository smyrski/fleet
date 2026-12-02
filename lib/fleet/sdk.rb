# typed: strict
# frozen_string_literal: true

require "json"
require "stringio"
require "sorbet-runtime"
require "fleet/sdk/tool"
require "fleet/sdk/schema"

module Fleet
  # Ruby side of the script SDK: introspect a script file into the shared tool manifest
  # shape and run one of its tools. The controller shells out to
  #   ruby -r fleet/sdk -e 'puts Fleet::SDK.introspect(ARGV[0])' <path>
  # and the scripts MCP server to
  #   ruby -r fleet/sdk -e 'exit Fleet::SDK.run_cli(ARGV)' <path> <tool>   (JSON args on stdin)
  #
  # Manifest entry (identical to the Python SDK's `python3 -m fleet.introspect`):
  #   { "name", "description", "input_schema", "timeout"?, "credentials"? }
  module SDK
    extend T::Sig

    # Load `path` and return the Fleet::Tool subclasses it defined, in definition order.
    sig { params(path: String).returns(T::Array[T.class_of(Tool)]) }
    def self.load_tools(path)
      raise Error, "script not found: #{path}" unless File.file?(path)

      before = Tool.registry.size
      # Wrapped in an anonymous module so a script never leaks top-level constants into the
      # host process and loading the same file twice defines fresh classes.
      Kernel.load(File.expand_path(path), true)
      T.must(Tool.registry[before..])
    end

    sig { params(path: String).returns(String) }
    def self.introspect(path)
      JSON.generate(load_tools(path).map { |klass| manifest_entry(klass) })
    end

    sig { params(klass: T.class_of(Tool)).returns(T::Hash[String, T.untyped]) }
    def self.manifest_entry(klass)
      entry = {
        "name" => klass.tool_name,
        "description" => klass.description,
        "input_schema" => Schema.input_schema(klass)
      }
      entry["timeout"] = klass.timeout unless klass.timeout.nil?
      entry["credentials"] = klass.credentials unless klass.credentials.empty?
      entry
    end

    sig { params(path: String, tool_name: String, args: T::Hash[String, T.untyped]).returns(T.untyped) }
    def self.run(path, tool_name, args)
      klass = load_tools(path).find { |k| k.tool_name == tool_name }
      raise Error, "no tool named #{tool_name.inspect} in #{path}" if klass.nil?

      T.unsafe(klass.new).call(**args.transform_keys(&:to_sym))
    end

    # CLI entry: argv = [path, tool]; JSON arguments on stdin, JSON result on stdout.
    # Failures print {"error": "..."} on stdout and return 1, like the Python runner.
    sig { params(argv: T::Array[String], stdin: T.any(IO, StringIO), stdout: T.any(IO, StringIO)).returns(Integer) }
    def self.run_cli(argv, stdin: $stdin, stdout: $stdout)
      path, tool_name = argv
      if path.nil? || tool_name.nil? || argv.size != 2
        warn "usage: ruby -r fleet/sdk -e 'exit Fleet::SDK.run_cli(ARGV)' <script.rb> <tool>"
        return 2
      end
      raw = stdin.read.to_s
      args = raw.strip.empty? ? {} : JSON.parse(raw)
      raise Error, "arguments must be a JSON object" unless args.is_a?(Hash)

      stdout.puts(JSON.generate(run(path, tool_name, args)))
      0
    rescue StandardError => e
      stdout.puts(JSON.generate({ "error" => "#{e.class}: #{e.message.lines.first.to_s.strip}" }))
      1
    end
  end
end
