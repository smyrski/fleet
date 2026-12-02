# typed: false
# frozen_string_literal: true

require "json"
require "fleet/agent_test"
require "support/factories"

RSpec.describe Fleet::AgentTest::Script do
  subject(:script) { described_class.new(test_case, run_id: "run_1", templates: templates) }

  let(:case_class) { Fleet::AgentTest::Case }
  let(:templates) { Fleet::MCP::Notion::Template.load_dir(Fleet::AgentTest::Runner::TEMPLATES_DIR) }
  let(:fixtures) { [] }
  let(:test_case) do
    case_class.new(name: "c", path: "c.yaml", tools: fixtures, approvals: [case_class::Approval.new(approved: true)],
                   humans: [case_class::HumanReply.new(text: "hi")])
  end
  let(:writeup_fields) do
    { "title" => "OOM", "service" => "checkout", "severity" => "high", "summary" => "s", "impact" => "i",
      "timeline" => ["t"], "evidence" => ["e"], "actions_taken" => ["none"] }
  end

  define_method(:invoke) do |name, arguments = {}, id: "c1"|
    server = name.start_with?("notion__") ? "notion" : nil
    call = Fleet::Contracts::ToolCall.new(id: id, name: name, arguments: arguments)
    script.invoke(Fleet::Contracts::ToolInvokeInput.new(run_id: "run_1", turn: 1, call: call, idempotency_key: "k",
                                                        tool: Factories.tool_schema(name: name, server: server)))
  end

  it "hands out approvals and human replies once" do
    expect(script.next_approval.approved).to be(true)
    expect(script.next_approval).to be_nil
    expect(script.next_human.text).to eq("hi")
    expect(script.next_human).to be_nil
  end

  context "with recorded tool results" do
    let(:fixtures) do
      [case_class::ToolFixture.new(tool: "shell", patterns: { "command" => /^kubectl get / }, content: "pods",
                                   exit_code: 0),
       case_class::ToolFixture.new(tool: "loki__query", content: "lines", repeat: true),
       case_class::ToolFixture.new(tool: "scripts__x", status: "error", content: "boom")]
    end

    it "returns the first unused matching fixture and records the arguments it was invoked with" do
      out = invoke("shell", { "command" => "kubectl get pods" })
      expect([out.status, out.content, out.exit_code, out.total_bytes]).to eq(["ok", "pods", 0, 4])
      expect(invoke("scripts__x").to_h.slice("status", "content")).to eq("status" => "error", "content" => "boom")
      expect(script.invoked).to eq("c1" => {})
      expect(script.problems).to eq([])
    end

    it "reuses repeat fixtures but not one-shot ones" do
      2.times { expect(invoke("loki__query").content).to eq("lines") }
      invoke("shell", { "command" => "kubectl get pods" })
      out = invoke("shell", { "command" => "kubectl get pods" })
      expect([out.status, out.content]).to eq(["error", "fleet test: no fixture matches this call"])
      expect(script.problems).to eq(['no fixture matches shell {"command":"kubectl get pods"}'])
    end
  end

  context "when not strict (a live replay)" do
    subject(:script) { described_class.new(test_case, run_id: "run_1", templates: templates, strict: false) }

    it "counts unanswered calls instead of failing the case" do
      2.times { expect(invoke("scripts__new").status).to eq("error") }
      expect([script.unreplayed, script.problems]).to eq([2, []])
    end
  end

  describe "notion tools" do
    let(:fixtures) do
      [case_class::ToolFixture.new(tool: "notion__create_writeup", arguments: { "fields" => { "title" => "Mine" } },
                                   content: "recorded")]
    end

    it "renders write-ups through the platform template and records them" do
      out = invoke("notion__create_writeup", { "template" => "investigation", "fields" => writeup_fields })
      expect(out.status).to eq("ok")
      expect(JSON.parse(out.content)).to eq("url" => "https://www.notion.so/fixture-page-1", "id" => "fixture-page-1",
                                            "title" => "checkout: OOM")
      expect(script.writeups.map(&:serialize)).to eq(
        [{ "template" => "investigation", "title" => "checkout: OOM", "url" => "https://www.notion.so/fixture-page-1" }]
      )
    end

    it "returns template validation errors before any fixture is consulted" do
      out = invoke("notion__create_writeup", { "template" => "investigation",
                                               "fields" => writeup_fields.merge("title" => "Mine").except("impact") })
      expect([out.status, out.content]).to eq(["error", "section 'impact' is required"])
      expect(invoke("notion__create_writeup", { "template" => "investigation", "fields" => "x" }).content)
        .to eq("field 'title' is required")
      expect(invoke("notion__create_writeup", { "template" => "nope", "fields" => {} }).content)
        .to eq("unknown template 'nope'")
      expect(script.writeups).to eq([])
    end

    it "lets a matching fixture replace the result of a valid write-up" do
      out = invoke("notion__create_writeup", { "template" => "investigation",
                                               "fields" => writeup_fields.merge("title" => "Mine") })
      expect(out.content).to eq("recorded")
      expect(script.writeups.map(&:title)).to eq(["checkout: Mine"])
    end

    it "serves reads and appends from the in-memory workspace" do
      invoke("notion__create_writeup", { "template" => "investigation", "fields" => writeup_fields })
      expect(JSON.parse(invoke("notion__search", { "query" => "oom" }).content)["results"])
        .to eq([{ "id" => "fixture-page-1", "url" => "https://www.notion.so/fixture-page-1",
                  "title" => "checkout: OOM" }])
      expect(JSON.parse(invoke("notion__search", { "query" => "oom", "limit" => 0 }).content)["results"]).to eq([])
      expect(JSON.parse(invoke("notion__get_page", { "page_id" => "fixture-page-1" }).content)["title"])
        .to eq("checkout: OOM")
      expect(invoke("notion__get_page", { "page_id" => "nope" }).content)
        .to eq("page nope not found in the fleet test workspace")
      append = { "template" => "investigation", "section" => "follow_ups", "content" => %w[a b] }
      expect(JSON.parse(invoke("notion__append_section", append.merge("page_id" => "fixture-page-1")).content))
        .to eq("appended_blocks" => 3)
      expect(invoke("notion__append_section", append.merge("page_id" => "nope")).status).to eq("error")
    end
  end
end
