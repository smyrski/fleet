# typed: strict
# frozen_string_literal: true

require "fileutils"
require "optparse"
require "stringio"
require "yaml"
require "sorbet-runtime"
require "fleet/agent_test/recorder"
require "fleet/cli/harness"

module Fleet
  module CLI
    # `fleet record <run-id> [--database-url URL] [--agent-dir DIR] [--name NAME] [--out FILE] [--rubric TEXT]...`
    # Turns a finished run in the registry into a `fleet test` case (design §15): its
    # trigger, the model's turns with their billed usage, the tool results as fixtures, the
    # approval decisions and human replies, expectations pinning what it did, and a
    # `baseline` for `fleet eval`. Writes `--out`, else `<agent-dir>/tests/cases/<name>.yaml`
    # (name defaults to `recorded_<run-id>`), else stdout. The registry is DATABASE_URL
    # unless `--database-url` names one. Exit 0 on success, 1 when the run cannot be
    # recorded, 2 on usage errors.
    class Record
      extend T::Sig

      USAGE = "usage: fleet record <run-id> [--database-url URL] [--agent-dir DIR] [--name NAME] [--out FILE] " \
              "[--rubric TEXT]..."

      Connect = T.type_alias { T.proc.params(url: String).returns(Registry::Store) }

      class Options < T::Struct
        prop :database_url, T.nilable(String), default: nil
        prop :agent_dir, T.nilable(String), default: nil
        prop :name, T.nilable(String), default: nil
        prop :out, T.nilable(String), default: nil
        prop :rubric, T::Array[String], default: []
      end

      sig do
        params(out: T.any(IO, StringIO), env: Harness::Env, connect: T.nilable(Connect)).void
      end
      def initialize(out: $stdout, env: ENV.to_h, connect: nil)
        @out = out
        @env = env
        @connect = T.let(connect || ->(url) { Harness.database_store(url, env) }, Connect)
      end

      sig { params(argv: T::Array[String]).returns(Integer) }
      def run(argv)
        options = Options.new(database_url: @env["DATABASE_URL"])
        run_id = parse(argv, options)
        url = options.database_url
        if run_id.nil? || url.nil?
          warn USAGE
          return 2
        end
        doc = AgentTest::Recorder.new(@connect.call(url)).record(run_id, rubric: options.rubric)
        write(YAML.dump(doc), destination(run_id, options))
        0
      rescue OptionParser::ParseError => e
        warn "fleet record: #{e.message}"
        2
      rescue AgentTest::Recorder::Error => e
        warn "fleet record: #{e.message}"
        1
      end

      private

      sig { params(run_id: String, options: Options).returns(T.nilable(String)) }
      def destination(run_id, options)
        return options.out if options.out

        dir = options.agent_dir
        dir && File.join(dir, AgentTest::Case::CASES_DIR, "#{options.name || "recorded_#{run_id}"}.yaml")
      end

      sig { params(yaml: String, path: T.nilable(String)).void }
      def write(yaml, path)
        return @out.print(yaml) if path.nil?

        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, yaml)
        @out.puts "wrote #{path}"
      end

      sig { params(argv: T::Array[String], options: Options).returns(T.nilable(String)) }
      def parse(argv, options)
        args = argv.dup
        OptionParser.new do |o|
          o.banner = USAGE
          o.on("--database-url URL", "Registry to read the run from (default DATABASE_URL)") do |v|
            options.database_url = v
          end
          o.on("--agent-dir DIR", "Write the case to DIR/tests/cases/") { |v| options.agent_dir = v }
          o.on("--name NAME", "Case name (default recorded_<run-id>)") { |v| options.name = v }
          o.on("--out FILE", "Write the case to FILE") { |v| options.out = v }
          o.on("--rubric TEXT", "A criterion for the judge model of fleet eval; repeatable") do |v|
            options.rubric << v
          end
        end.parse!(args)
        args.first
      end
    end
  end
end
