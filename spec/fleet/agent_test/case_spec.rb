# typed: false
# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require "yaml"
require "fleet/agent_test"

RSpec.describe Fleet::AgentTest::Case do
  let(:dir) { Dir.mktmpdir("fleet-case") }
  let(:cases) { File.join(dir, "tests", "cases") }
  let(:fixtures) { File.join(dir, "tests", "fixtures") }

  before do
    FileUtils.mkdir_p(cases)
    FileUtils.mkdir_p(fixtures)
  end

  after { FileUtils.rm_rf(dir) }

  define_method(:write_case) do |name, doc|
    path = File.join(cases, "#{name}.yaml")
    File.write(path, doc.is_a?(String) ? doc : YAML.dump(doc))
    path
  end

  define_method(:load) do |doc|
    described_class.load(write_case("c", doc), dir)
  end

  define_method(:error_for) do |doc|
    load(doc)
    raise "expected an error"
  rescue described_class::Error => e
    e.message
  end

  describe "a case using every section" do
    subject(:loaded) do
      File.write(File.join(fixtures, "alert.json"), '{"alert": "KubePodCrashLooping"}')
      File.write(File.join(fixtures, "logs.txt"), "OOMKilled\n")
      load(full)
    end

    let(:full) do
      {
        "description" => "full case",
        "trigger" => { "source" => "alertmanager", "payload_file" => "alert.json", "labels" => { "team" => 1 } },
        "budget" => { "max_turns" => 3, "max_tool_calls" => 4 },
        "model" => [
          { "text" => "looking", "tool_calls" => [{ "name" => "shell", "arguments" => { "command" => "ls" } },
                                                  { "id" => "mine", "name" => "finish" }],
            "usage" => { "input_tokens" => 10, "output_tokens" => 2, "cache_read_tokens" => 3 } },
          { "match" => { "tool_result" => "OOMKilled" }, "error" => { "status" => 529 }, "repeat" => true }
        ],
        "tools" => [
          { "tool" => "shell", "arguments" => { "command" => "ls" }, "arguments_match" => { "command" => "^l" },
            "status" => "error", "result_file" => "logs.txt", "exit_code" => 1, "repeat" => true },
          { "tool" => "loki__query", "result" => { "lines" => 1 } },
          { "tool" => "scripts__x", "result" => 7 }
        ],
        "approvals" => [{ "approved" => false, "approver" => "@a", "note" => "no" }, { "approved" => true }],
        "humans" => [{ "from" => "alice", "text" => "yes" }, { "text" => "ok" }],
        "expect" => {
          "status" => "succeeded", "tools_called" => ["shell"], "tools_not_called" => ["ask_human"],
          "calls" => [{ "tool" => "shell", "arguments" => { "command" => "ls" },
                        "arguments_match" => { "command" => "s$" }, "status" => "denied" }, { "tool" => "finish" }],
          "summary_includes" => ["a"], "summary_excludes" => ["b"], "actions_taken_includes" => ["c"],
          "max_turns" => 5, "max_tool_calls" => 6, "max_cost_micros" => 7
        }
      }
    end

    it "reads the trigger and budget" do
      expect([loaded.name, loaded.description, loaded.source, loaded.payload, loaded.labels])
        .to eq(["c", "full case", "alertmanager", { "alert" => "KubePodCrashLooping" }, { "team" => "1" }])
      expect([loaded.max_turns, loaded.max_tool_calls]).to eq([3, 4])
    end

    it "reads the model turns as a fake-LLM script named after the case" do
      expect(loaded.model.name).to eq("c")
      first, second = loaded.model.responses
      expect(first.tool_calls.map { |c| [c.name, c.id, c.arguments] })
        .to eq([["shell", nil, { "command" => "ls" }], ["finish", "mine", {}]])
      expect([first.text, first.usage.input_tokens, first.usage.output_tokens, first.usage.cache_read_tokens])
        .to eq(["looking", 10, 2, 3])
      expect([second.match.tool_result, second.error.status, second.repeat]).to eq(["OOMKilled", 529, true])
    end

    it "reads tool fixtures from inline values and fixture files" do
      shell, loki, script = loaded.tools
      expect([shell.status, shell.content, shell.exit_code, shell.repeat]).to eq(["error", "OOMKilled\n", 1, true])
      expect(shell.patterns["command"]).to eq(/^l/)
      expect([loki.content, loki.status, loki.repeat]).to eq(['{"lines":1}', "ok", false])
      expect(script.content).to eq("7")
    end

    it "reads approvals and human replies" do
      expect(loaded.approvals.map(&:serialize)).to eq([{ "approved" => false, "approver" => "@a", "note" => "no" },
                                                       { "approved" => true, "approver" => "fleet-test" }])
      expect(loaded.humans.map { |h| [h.from, h.text] }).to eq([%w[alice yes], %w[fleet-test ok]])
    end

    it "reads the expectations" do
      e = loaded.expect
      expect([e.status, e.tools_called, e.tools_not_called, e.summary_includes, e.summary_excludes,
              e.actions_taken_includes, e.max_turns, e.max_tool_calls, e.max_cost_micros])
        .to eq(["succeeded", ["shell"], ["ask_human"], ["a"], ["b"], ["c"], 5, 6, 7])
      expect(e.calls.map { |x| [x.tool, x.arguments, x.patterns, x.status] })
        .to eq([["shell", { "command" => "ls" }, { "command" => /s$/ }, "denied"], ["finish", {}, {}, "ok"]])
    end
  end

  it "defaults an empty case to an api trigger with no script and no assertions" do
    c = load({})
    expect([c.source, c.payload, c.labels, c.model.responses, c.tools, c.max_turns]).to eq(["api", {}, {}, [], [], nil])
    expect(c.expect.status).to be_nil
  end

  it "takes an inline payload" do
    expect(load("trigger" => { "payload" => { "text" => "hi" } }).payload).to eq("text" => "hi")
  end

  it "loads all cases sorted by name, optionally filtered" do
    write_case("b_case", {})
    write_case("a_case", {})
    expect(described_class.load_all(dir).map(&:name)).to eq(%w[a_case b_case])
    expect(described_class.load_all(dir, only: ["b_case"]).map(&:name)).to eq(["b_case"])
  end

  it "rejects malformed documents with the file and key in the message" do
    {
      "- 1\n" => "must be a mapping",
      "a: [\n" => "not valid YAML",
      { "bogus" => 1 } => "unknown keys: bogus",
      { "trigger" => { "payload_file" => "missing.json" } } =>
        "trigger.payload_file: tests/fixtures/missing.json does not exist",
      { "trigger" => { "payload_file" => "../../agent.yaml" } } => "escapes tests/fixtures",
      { "budget" => { "max_turns" => -1 } } => "budget.max_turns: must be a non-negative integer",
      { "model" => { "text" => "x" } } => "model: must be a list",
      { "model" => [{ "tool_calls" => [{ "arguments" => {} }] }] } =>
        "model: tool_calls[].name must be a non-empty string",
      { "model" => [{ "usage" => { "input_tokens" => -1 } }] } =>
        "model: usage.input_tokens must be a non-negative integer",
      { "model" => [{ "cost_micros" => 1 }] } => "model: responses[0]: unknown keys cost_micros",
      { "model" => [{}, { "hold" => "gate" }] } => "model[1].hold: gates are not supported by fleet test",
      { "model" => [], "model_file" => "x.yaml" } => "model_file: give model or model_file, not both",
      { "tools" => [{ "result" => "x" }] } => "tools[0]: tool is required",
      { "tools" => [{ "tool" => "shell",
                      "status" => "denied" }] } => "tools[0].status: must be one of ok, error, timeout",
      { "tools" => [{ "tool" => "shell", "arguments_match" => { "command" => "(" } }] } =>
        "tools[0].arguments_match.command: invalid regex",
      { "approvals" => [{ "approved" => "yes" }] } => "approvals[0].approved: must be true or false",
      { "humans" => [{ "from" => "a" }] } => "humans[0]: text is required",
      { "expect" => { "calls" => [{ "status" => "ok" }] } } => "expect.calls[0]: tool is required",
      { "expect" => { "calls" => [{ "tool" => "x", "status" => "maybe" }] } } =>
        "expect.calls[0].status: must be one of ok, denied, error"
    }.each do |doc, message|
      expect(error_for(doc)).to include(message)
    end
  end

  it "reads the model from a fake-LLM script file, the format the end-to-end suite uses" do
    File.write(File.join(fixtures, "turns.yaml"), YAML.dump("name" => "shared", "responses" => [{ "text" => "hi" }]))
    File.write(File.join(fixtures, "held.yaml"), YAML.dump("responses" => [{ "hold" => "g" }]))
    File.write(File.join(fixtures, "bad.yaml"), YAML.dump("responses" => [{ "nope" => 1 }]))
    File.write(File.join(fixtures, "empty.yaml"), YAML.dump({}))
    script = load("model_file" => "turns.yaml").model
    expect([script.name, script.responses.map(&:text)]).to eq(["c", ["hi"]])
    expect(load("model_file" => "empty.yaml").model.responses).to eq([])
    expect(error_for("model_file" => "held.yaml")).to include("model_file[0].hold: gates are not supported")
    expect(error_for("model_file" => "bad.yaml")).to include("model_file: responses[0]: unknown keys nope")
    expect(error_for("model_file" => "missing.yaml")).to include("model_file: tests/fixtures/missing.yaml does not")
  end

  it "names the file alone for a document-level error" do
    expect(error_for("- 1\n")).to eq("#{File.join(cases, 'c.yaml')}: must be a mapping")
  end

  it "rejects a payload file that is not JSON or not an object" do
    File.write(File.join(fixtures, "bad.json"), "{")
    File.write(File.join(fixtures, "list.json"), "[1]")
    expect(error_for("trigger" => { "payload_file" => "bad.json" })).to include("bad.json is not valid JSON")
    expect(error_for("trigger" => { "payload_file" => "list.json" }))
      .to include("trigger.payload_file: must be a mapping")
  end
end
