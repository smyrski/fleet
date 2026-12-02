# typed: strict
# frozen_string_literal: true

require "json"
require "yaml"
require "sorbet-runtime"
require "fleet/contracts"
require "fleet/testing/fake_llm/script"

module Fleet
  module AgentTest
    # One `tests/cases/<name>.yaml` file (design §15): a trigger payload, the model's turns
    # and the tool results it will see (fixtures), scripted approvals and human replies,
    # and the assertions the run must meet. `*_file` keys name files under
    # `tests/fixtures/`. Unknown keys are errors so a typo never silently weakens a test.
    #
    # The model's turns are the `responses` of a fake-LLM script (docs/e2e.md), the same
    # format the end-to-end suite uses, given inline as `model:` or as a script file with
    # `model_file:`. The real brain sends each model call to the fake, which answers with
    # the first unused response whose `match` holds.
    class Case < T::Struct
      extend T::Sig

      class Error < StandardError; end

      CASES_DIR = "tests/cases"
      FIXTURES_DIR = "tests/fixtures"

      # A recorded tool result: the first unused entry whose tool and arguments match the
      # call is returned. `arguments` is a subset match; `arguments_match` holds a regex
      # per argument, matched against its string form.
      class ToolFixture < T::Struct
        const :tool, String
        const :arguments, T::Hash[String, T.untyped], default: {}
        const :patterns, T::Hash[String, Regexp], default: {}
        const :status, String, default: Contracts::ToolStatus::OK
        const :content, String, default: ""
        const :exit_code, T.nilable(Integer), default: nil
        const :repeat, T::Boolean, default: false
      end

      class Approval < T::Struct
        const :approved, T::Boolean
        const :approver, String, default: "fleet-test"
        const :note, T.nilable(String), default: nil
      end

      class HumanReply < T::Struct
        const :from, String, default: "fleet-test"
        const :text, String
      end

      # A tool call the run must contain, with the outcome it must have had.
      class CallExpectation < T::Struct
        const :tool, String
        const :arguments, T::Hash[String, T.untyped], default: {}
        const :patterns, T::Hash[String, Regexp], default: {}
        const :status, String, default: "ok" # ok | denied | error
      end

      class Expectation < T::Struct
        const :status, T.nilable(String), default: nil
        const :tools_called, T::Array[String], default: []
        const :tools_not_called, T::Array[String], default: []
        const :calls, T::Array[CallExpectation], default: []
        const :summary_includes, T::Array[String], default: []
        const :summary_excludes, T::Array[String], default: []
        const :actions_taken_includes, T::Array[String], default: []
        const :max_turns, T.nilable(Integer), default: nil
        const :max_tool_calls, T.nilable(Integer), default: nil
        const :max_cost_micros, T.nilable(Integer), default: nil
      end

      CASE_KEYS = %w[description trigger budget model model_file tools approvals humans expect baseline rubric].freeze
      TRIGGER_KEYS = %w[source payload payload_file labels].freeze
      BUDGET_KEYS = %w[max_turns max_tool_calls].freeze
      FIXTURE_KEYS = %w[tool arguments arguments_match status result result_file exit_code repeat].freeze
      APPROVAL_KEYS = %w[approved approver note].freeze
      HUMAN_KEYS = %w[from text].freeze
      EXPECT_KEYS = %w[status tools_called tools_not_called calls summary_includes summary_excludes
                       actions_taken_includes max_turns max_tool_calls max_cost_micros].freeze
      EXPECT_CALL_KEYS = %w[tool arguments arguments_match status].freeze
      CALL_STATUSES = %w[ok denied error].freeze
      BASELINE_KEYS = %w[run_id bundle_hash status turns tool_calls cost_micros summary].freeze

      const :name, String
      const :path, String
      const :description, String, default: ""
      const :source, String, default: "api"
      const :payload, T::Hash[String, T.untyped], default: {}
      const :labels, T::Hash[String, String], default: {}
      const :max_turns, T.nilable(Integer), default: nil
      const :max_tool_calls, T.nilable(Integer), default: nil
      const :model, Testing::FakeLLM::Script, default: Testing::FakeLLM::Script.new
      const :tools, T::Array[ToolFixture], default: []
      const :approvals, T::Array[Approval], default: []
      const :humans, T::Array[HumanReply], default: []
      const :expect, Expectation, default: Expectation.new
      # What the recorded run did (`fleet record`): run_id, bundle_hash, status, turns,
      # tool_calls, cost_micros, summary. `fleet eval` compares a replay against it.
      const :baseline, T::Hash[String, T.untyped], default: {}
      # Criteria a judge model grades the run's outcome on (`fleet eval` only).
      const :rubric, T::Array[String], default: []

      # Every case under `<agent_dir>/tests/cases`, sorted by name; `only` filters by name.
      sig { params(agent_dir: String, only: T::Array[String]).returns(T::Array[Case]) }
      def self.load_all(agent_dir, only: [])
        paths = Dir.glob(File.join(agent_dir, CASES_DIR, "*.yaml"))
        paths = paths.select { |p| only.include?(File.basename(p, ".yaml")) } unless only.empty?
        paths.map { |p| load(p, agent_dir) }.sort_by(&:name)
      end

      sig { params(path: String, agent_dir: String).returns(Case) }
      def self.load(path, agent_dir)
        raw = YAML.safe_load_file(path, aliases: false)
        Loader.new(path, File.join(agent_dir, FIXTURES_DIR)).build(raw)
      rescue Psych::Exception => e
        raise Error, "#{path}: not valid YAML: #{e.message}"
      end

      # Turns the parsed YAML into a Case, naming the offending key on any error.
      class Loader
        extend T::Sig

        sig { params(path: String, fixtures_dir: String).void }
        def initialize(path, fixtures_dir)
          @path = path
          @fixtures_dir = fixtures_dir
        end

        sig { params(raw: T.untyped).returns(Case) }
        def build(raw) # rubocop:disable Metrics/AbcSize
          doc = hash(raw, "", CASE_KEYS)
          trigger = hash(doc["trigger"] || {}, "trigger", TRIGGER_KEYS)
          budget = hash(doc["budget"] || {}, "budget", BUDGET_KEYS)
          Case.new(
            name: File.basename(@path, ".yaml"), path: @path, description: doc["description"].to_s,
            source: (trigger["source"] || "api").to_s, payload: payload(trigger),
            labels: hash(trigger["labels"] || {}, "trigger.labels", nil).transform_values(&:to_s),
            max_turns: integer(budget["max_turns"], "budget.max_turns"),
            max_tool_calls: integer(budget["max_tool_calls"], "budget.max_tool_calls"),
            model: model(doc),
            tools: items(doc["tools"], "tools") { |f, where| tool_fixture(f, where) },
            approvals: items(doc["approvals"], "approvals") { |a, where| approval(a, where) },
            humans: items(doc["humans"], "humans") { |h, where| human(h, where) },
            expect: expectation(hash(doc["expect"] || {}, "expect", EXPECT_KEYS)),
            baseline: hash(doc["baseline"] || {}, "baseline", BASELINE_KEYS),
            rubric: strings(doc["rubric"], "rubric")
          )
        end

        private

        sig { params(trigger: T::Hash[String, T.untyped]).returns(T::Hash[String, T.untyped]) }
        def payload(trigger)
          file = trigger["payload_file"]
          return hash(trigger["payload"] || {}, "trigger.payload", nil) if file.nil?

          parsed = JSON.parse(read_fixture(file.to_s, "trigger.payload_file"))
          hash(parsed, "trigger.payload_file", nil)
        rescue JSON::ParserError => e
          fail!("trigger.payload_file", "#{file} is not valid JSON: #{e.message}")
        end

        # Each element of an optional list, with its location for error messages.
        sig do
          type_parameters(:U)
            .params(raw: T.untyped, where: String, blk: T.proc.params(item: T.untyped, where: String)
                                                      .returns(T.type_parameter(:U)))
            .returns(T::Array[T.type_parameter(:U)])
        end
        def items(raw, where, &blk)
          list(raw, where).each_with_index.map { |item, i| blk.call(item, "#{where}[#{i}]") }
        end

        # The fake-LLM script, named after the case. Nobody opens gates in `fleet test`, so a
        # `hold` would only stall the run until the fake gives up; it is refused here.
        sig { params(doc: T::Hash[String, T.untyped]).returns(Testing::FakeLLM::Script) }
        def model(doc)
          file = doc["model_file"]
          fail!("model_file", "give model or model_file, not both") if file && doc.key?("model")
          where = file ? "model_file" : "model"
          responses = file ? script_file(file.to_s) : list(doc["model"], "model")
          script = begin
            Testing::FakeLLM::Script.parse("name" => File.basename(@path, ".yaml"), "responses" => responses)
          rescue Testing::FakeLLM::ScriptError => e
            fail!(where, e.message)
          end
          held = script.responses.index(&:hold)
          fail!("#{where}[#{held}].hold", "gates are not supported by fleet test") if held
          script
        end

        # The `responses` of a fake-LLM script file under tests/fixtures/.
        sig { params(file: String).returns(T.untyped) }
        def script_file(file)
          hash(YAML.safe_load(read_fixture(file, "model_file"), aliases: false), "model_file", %w[name responses])
            .fetch("responses", [])
        end

        sig { params(raw: T.untyped, where: String).returns(ToolFixture) }
        def tool_fixture(raw, where)
          f = hash(raw, where, FIXTURE_KEYS)
          tool = f["tool"] or fail!(where, "tool is required")
          status = (f["status"] || Contracts::ToolStatus::OK).to_s
          statuses = [Contracts::ToolStatus::OK, Contracts::ToolStatus::ERROR, Contracts::ToolStatus::TIMEOUT]
          fail!("#{where}.status", "must be one of #{statuses.join(', ')}") unless statuses.include?(status)
          ToolFixture.new(tool: tool.to_s, arguments: hash(f["arguments"] || {}, "#{where}.arguments", nil),
                          patterns: patterns(f["arguments_match"], "#{where}.arguments_match"), status: status,
                          content: result(f, where), exit_code: integer(f["exit_code"], "#{where}.exit_code"),
                          repeat: f["repeat"] == true)
        end

        sig { params(fixture: T::Hash[String, T.untyped], where: String).returns(String) }
        def result(fixture, where)
          file = fixture["result_file"]
          return read_fixture(file.to_s, "#{where}.result_file") unless file.nil?

          value = fixture["result"]
          value.is_a?(Hash) || value.is_a?(Array) ? JSON.generate(value) : value.to_s
        end

        sig { params(raw: T.untyped, where: String).returns(Approval) }
        def approval(raw, where)
          a = hash(raw, where, APPROVAL_KEYS)
          fail!("#{where}.approved", "must be true or false") unless [true, false].include?(a["approved"])
          Approval.new(approved: a["approved"], approver: (a["approver"] || "fleet-test").to_s, note: a["note"]&.to_s)
        end

        sig { params(raw: T.untyped, where: String).returns(HumanReply) }
        def human(raw, where)
          h = hash(raw, where, HUMAN_KEYS)
          text = h["text"] or fail!(where, "text is required")
          HumanReply.new(from: (h["from"] || "fleet-test").to_s, text: text.to_s)
        end

        sig { params(raw: T::Hash[String, T.untyped]).returns(Expectation) }
        def expectation(raw)
          e = raw
          Expectation.new(
            status: e["status"]&.to_s, tools_called: strings(e["tools_called"], "expect.tools_called"),
            tools_not_called: strings(e["tools_not_called"], "expect.tools_not_called"),
            calls: items(e["calls"], "expect.calls") { |c, where| call_expectation(c, where) },
            summary_includes: strings(e["summary_includes"], "expect.summary_includes"),
            summary_excludes: strings(e["summary_excludes"], "expect.summary_excludes"),
            actions_taken_includes: strings(e["actions_taken_includes"], "expect.actions_taken_includes"),
            max_turns: integer(e["max_turns"], "expect.max_turns"),
            max_tool_calls: integer(e["max_tool_calls"], "expect.max_tool_calls"),
            max_cost_micros: integer(e["max_cost_micros"], "expect.max_cost_micros")
          )
        end

        sig { params(raw: T.untyped, where: String).returns(CallExpectation) }
        def call_expectation(raw, where)
          c = hash(raw, where, EXPECT_CALL_KEYS)
          tool = c["tool"] or fail!(where, "tool is required")
          status = (c["status"] || "ok").to_s
          fail!("#{where}.status", "must be one of #{CALL_STATUSES.join(', ')}") unless CALL_STATUSES.include?(status)
          CallExpectation.new(tool: tool.to_s, arguments: hash(c["arguments"] || {}, "#{where}.arguments", nil),
                              patterns: patterns(c["arguments_match"], "#{where}.arguments_match"), status: status)
        end

        sig { params(raw: T.untyped, where: String).returns(T::Hash[String, Regexp]) }
        def patterns(raw, where)
          hash(raw || {}, where, nil).to_h do |key, source|
            [key, Regexp.new(source.to_s)]
          rescue RegexpError => e
            fail!("#{where}.#{key}", "invalid regex: #{e.message}")
          end
        end

        sig { params(file: String, where: String).returns(String) }
        def read_fixture(file, where)
          path = File.expand_path(file, @fixtures_dir)
          fail!(where, "#{file} escapes #{FIXTURES_DIR}") unless path.start_with?("#{File.expand_path(@fixtures_dir)}/")
          fail!(where, "#{FIXTURES_DIR}/#{file} does not exist") unless File.file?(path)
          File.read(path)
        end

        sig { params(raw: T.untyped, where: String, keys: T.nilable(T::Array[String])).returns(T::Hash[String, T.untyped]) }
        def hash(raw, where, keys)
          fail!(where, "must be a mapping") unless raw.is_a?(Hash)
          unknown = keys.nil? ? [] : raw.keys.map(&:to_s) - keys
          fail!(where, "unknown keys: #{unknown.join(', ')}") unless unknown.empty?
          raw.transform_keys(&:to_s)
        end

        sig { params(raw: T.untyped, where: String).returns(T::Array[T.untyped]) }
        def list(raw, where)
          return [] if raw.nil?

          fail!(where, "must be a list") unless raw.is_a?(Array)
          raw
        end

        sig { params(raw: T.untyped, where: String).returns(T::Array[String]) }
        def strings(raw, where)
          list(raw, where).map(&:to_s)
        end

        sig { params(raw: T.untyped, where: String).returns(T.nilable(Integer)) }
        def integer(raw, where)
          return nil if raw.nil?

          fail!(where, "must be a non-negative integer") unless raw.is_a?(Integer) && raw >= 0
          raw
        end

        sig { params(where: String, message: String).returns(T.noreturn) }
        def fail!(where, message)
          prefix = where.empty? ? @path : "#{@path}: #{where}"
          raise Error, "#{prefix}: #{message}"
        end
      end
    end
  end
end
