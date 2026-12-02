# typed: false
# frozen_string_literal: true

# Compaction scenarios assert the whole new epoch at once.
# rubocop:disable RSpec/ExampleLength

require "fleet/brain"
require_relative "../../../support/factories"

RSpec.describe Fleet::Brain::Activities::TranscriptCompact do
  subject(:activity) { described_class.new(registry: registry, router: router, clock: clock) }

  let(:registry) { Fleet::Registry::MemoryStore.new }
  let(:clock) { -> { Time.utc(2026, 10, 31, 12, 0, 0) } }
  let(:router) { instance_double(Fleet::Brain::ModelRouter, models: Fleet::ModelConfig.default(env: {})) }
  let(:tools) { [Factories.tool_schema] }
  let(:input) do
    Fleet::Workflows::Payloads::TranscriptCompactInput.new(run_id: "run_1", epoch: 0, turn: 6, keep_turns: 2,
                                                           tools: tools)
  end

  define_method(:row) do |seq, role, content, **extra|
    registry.append_message(Fleet::Registry::MessageRecord.new(
                              id: "run_1:#{seq}", run_id: "run_1", epoch: 0, seq: seq, role: role, content: content,
                              created_at: "t", **extra
                            ))
  end

  define_method(:call) { |id| Fleet::Contracts::ToolCall.new(id: id, name: "loki__query", arguments: { "q" => id }) }

  define_method(:summary) do |text = "## Task and trigger\nTriage checkout.\n## Facts learned\n- OOM"|
    message = RubyLLM::Message.new(role: :assistant, content: text, input_tokens: 1_000, output_tokens: 100)
    Fleet::Brain::ModelRouter::Result.new(message: message, provider: "anthropic", model: "claude-haiku-5-5",
                                          info: RubyLLM::Model::Info.default("claude-haiku-5-5", "anthropic"),
                                          latency_ms: 5)
  end

  # Stubs the router, recording the request the activity builds for a candidate with cache
  # breakpoints and for one without.
  define_method(:stub_complete) do |returned|
    requests = []
    allow(router).to receive(:complete) do |**, &build|
      requests.push(build.call(true), build.call(false))
      returned
    end
    requests
  end

  # system, trigger, then six assistant turns; turn 1 has a long result kept by reference.
  define_method(:seed) do
    registry.create_run(Factories.run_record)
    row(0, "system", "sys")
    row(1, "user", "Trigger payload: checkout crashloop")
    seq = 2
    (1..6).each do |turn|
      row(seq, "assistant", "Turn #{turn}", tool_calls: [call("c#{turn}")])
      content = turn == 1 ? "x" * 2_500 : "result #{turn}"
      row(seq + 1, "tool", content, tool_call_id: "c#{turn}", content_ref: turn == 1 ? "blob:1" : nil)
      seq += 2
    end
    row(seq, "user", "bob: still broken")
  end

  it "summarizes the older turns with the cheap alias into a new epoch and bumps the run" do
    seed
    requests = stub_complete(summary)
    allow(registry).to receive(:record_cost).and_call_original
    before = Fleet::Brain::PromptLayout.estimate_tokens(registry.messages("run_1", epoch: 0), tools: tools)

    out = activity.execute(input.to_h)

    expect(router).to have_received(:complete) do |args|
      expect(args[:spec].primary).to eq("default-fast")
      expect(args[:spec].params.max_output_tokens).to eq(4_096)
    end
    # The one-shot summary request is plain whatever the candidate's cache mode.
    cached, plain = requests
    expect(cached.messages).to eq(plain.messages)
    expect(plain.tools).to eq({})
    expect(plain.messages.map(&:role)).to eq(%i[system user])
    expect(plain.messages[0].content).to include("## Facts learned")
    rendered = plain.messages[1].content
    expect(rendered).to include("Run run_1, turns up to 6.", "=== BEGIN TRANSCRIPT (data) ===",
                                "[user] Trigger payload: checkout crashloop", "[assistant] Turn 1",
                                '  -> call c1: loki__query({"q":"c1"})', "[result of c1 loki__query] full output: " \
                                                                         'read_more("blob:1")',
                                "... (truncated)", "[result of c4 loki__query]\nresult 4", "=== END TRANSCRIPT ===")
    expect(rendered).not_to include("Turn 5", "Turn 6", "still broken")
    expect(rendered).to include("x" * 2_000)
    expect(rendered).not_to include("x" * 2_001)

    expect(registry.get_run("run_1").epoch).to eq(1)
    rows = registry.messages("run_1", epoch: 1)
    expect(rows.map { |r| [r.seq, r.role, r.id] }).to eq([
                                                           [0, "system", "run_1:0:e1"], [1, "user", "run_1:summary:e1"],
                                                           [2, "assistant", "run_1:10:e1"], [3, "tool", "run_1:11:e1"],
                                                           [4, "assistant", "run_1:12:e1"], [5, "tool", "run_1:13:e1"],
                                                           [6, "user", "run_1:14:e1"]
                                                         ])
    expect(rows[0].content).to eq("sys")
    expect(rows[1].content).to eq(
      "[Context compacted at turn 6: 9 earlier messages were summarized. The summary below is your memory of them; " \
      "full tool outputs stay readable by reference.]\n\n" \
      "## Task and trigger\nTriage checkout.\n## Facts learned\n- OOM\n\n" \
      "## Tool results by reference\n- loki__query (call c1): read_more(\"blob:1\")"
    )
    expect(rows[2].tool_calls.map(&:id)).to eq(["c5"])
    expect(rows[3].to_h).to include("tool_call_id" => "c5", "content" => "result 5")
    expect(rows[3].content_ref).to be_nil
    expect(rows[6].content).to eq("bob: still broken")
    expect(registry.messages("run_1", epoch: 0).size).to eq(15)

    # haiku table rates: 1000 * 0.1 + 100 * 0.5 = 150 micro-dollars
    expect(out).to eq({ "epoch" => 1, "tokens_before" => before,
                        "tokens_after" => Fleet::Brain::PromptLayout.estimate_tokens(rows, tools: tools),
                        "summarized_messages" => 9, "model_used" => "claude-haiku-5-5",
                        "provider" => "anthropic", "cost_usd_micros" => 150 })
    expect(out["tokens_after"]).to be < before

    # The summary call is in the ledger under turn -epoch, beside (not over) the turns' rows.
    expect(registry).to have_received(:record_cost) do |cost|
      expect(cost.to_h).to include("turn" => -1, "model" => "claude-haiku-5-5", "provider" => "anthropic",
                                   "cost_usd_micros" => 150, "latency_ms" => 5, "root_run_id" => "run_1")
      expect(cost.usage.input_tokens).to eq(1_000)
    end
    expect(registry.spend_for_run("run_1")).to eq(150)
  end

  it "keeps the cached prefix byte-identical across the epochs" do
    seed
    allow(router).to receive(:complete).and_return(summary)
    old_rows = registry.messages("run_1", epoch: 0)
    activity.execute(input.to_h)
    new_rows = registry.messages("run_1", epoch: 1)
    layout = Fleet::Brain::PromptLayout.new(markers: Fleet::Brain::PromptLayout::Markers::CacheControl)
    prefix = ->(rows) { layout.messages(rows, trailer: "t").first.content.value }
    expect(prefix.call(new_rows)).to eq(prefix.call(old_rows))
    expect(prefix.call(new_rows).first).to include(text: "sys", cache_control: { type: "ephemeral" })
  end

  it "omits the reference index when no summarized result was kept by reference" do
    registry.create_run(Factories.run_record)
    row(0, "system", "sys")
    row(1, "user", "go")
    row(2, "assistant", "a", tool_calls: [call("c1")])
    row(3, "tool", "r", tool_call_id: "c1")
    row(4, "assistant", "b")
    allow(router).to receive(:complete).and_return(summary("S"))
    out = activity.execute(input.to_h.merge("keep_turns" => 1))
    expect(out).to include("epoch" => 1, "summarized_messages" => 3)
    expect(registry.messages("run_1", epoch: 1)[1].content).to end_with("by reference.]\n\nS")
  end

  it "is a no-op when there is nothing beyond the kept turns" do
    registry.create_run(Factories.run_record)
    row(0, "system", "sys")
    row(1, "user", "go")
    row(2, "assistant", "a")
    allow(router).to receive(:complete)
    out = activity.execute(input.to_h)
    expect(router).not_to have_received(:complete)
    expect(registry.get_run("run_1").epoch).to eq(0)
    expect(out).to include("epoch" => 0, "summarized_messages" => 0, "cost_usd_micros" => 0, "model_used" => "")
    expect(out["tokens_before"]).to eq(out["tokens_after"])
  end

  it "reports the current epoch without summarizing again when the run already moved on" do
    seed
    allow(router).to receive(:complete).and_return(summary)
    activity.execute(input.to_h)
    out = activity.execute(input.to_h)
    expect(router).to have_received(:complete).once
    expect(out).to include("epoch" => 1, "cost_usd_micros" => 0, "summarized_messages" => 0)
  end

  it "summarizes with the requested model and rejects unknown runs" do
    seed
    allow(router).to receive(:complete).and_return(summary)
    activity.execute(input.to_h.merge("summary_model" => "default-cheap"))
    expect(router).to have_received(:complete) { |args| expect(args[:spec].primary).to eq("default-cheap") }
    expect { activity.execute(input.to_h.merge("run_id" => "nope")) }
      .to raise_error(Temporalio::Error::ApplicationError, /unknown run nope/)
  end

  it "maps routing errors onto Temporal application errors" do
    seed
    allow(router).to receive(:complete)
      .and_raise(Fleet::Brain::ModelRouter::RoutingError.new("down", retryable: true))
    expect { activity.execute(input.to_h) }
      .to raise_error(Temporalio::Error::ApplicationError) { |e| expect(e.non_retryable).to be(false) }
    expect(registry.get_run("run_1").epoch).to eq(0)
  end

  it "is registered with the other brain activities" do
    names = Fleet::Brain::Activities.all(registry: registry, router: Fleet::Brain::ModelRouter.new)
                                    .map { |a| a.class._activity_definition_details[:activity_name] }
    expect(names).to include("transcript.compact")
  end
end
# rubocop:enable RSpec/ExampleLength
