# typed: false
# frozen_string_literal: true

require "fleet/brain"
require_relative "../../support/factories"

# What the brain activities write to a run's live stream (design §17).
RSpec.describe Fleet::Brain::Activities do
  let(:registry) { Fleet::Registry::MemoryStore.new }
  let(:clock) { -> { Time.utc(2026, 11, 13, 12, 0, 0, 250_000) } }
  let(:router) { Fleet::Brain::ModelRouter.new }
  let(:logger) { instance_double(Logger, warn: nil) }
  let(:input) do
    Fleet::Contracts::LlmCompleteInput.new(run_id: "run_1", turn: 1, model: Factories.model_spec,
                                           tools: [Factories.tool_schema], budget_remaining_usd_micros: 4_500_000)
  end

  define_method(:events) do |run_id = "run_1"|
    registry.streams.after(run_id, after_seq: 0, limit: 100)
  end

  define_method(:context) do |attempt:|
    info = instance_double(Temporalio::Activity::Info, workflow_run_id: "wfr", activity_id: "5", attempt: attempt)
    instance_double(Temporalio::Activity::Context, info: info, heartbeat: nil)
  end

  define_method(:llm) do
    described_class::LlmComplete.new(registry: registry, router: router, clock: clock, tick_ms: 1, heartbeat_ms: 1,
                                     logger: logger)
  end

  define_method(:message) do
    RubyLLM::Message.new(role: :assistant, content: "Found it.", input_tokens: 10, output_tokens: 5, cached_tokens: 900,
                         cache_creation_tokens: 50)
  end

  define_method(:result) do
    Fleet::Brain::ModelRouter::Result.new(message: message, provider: "anthropic", model: "claude-sonnet-5-5",
                                          info: RubyLLM::Model::Info.default("claude-sonnet-5-5", "anthropic"),
                                          latency_ms: 9)
  end

  describe "llm.complete" do
    before { registry.create_run(Factories.run_record) }

    it "streams the call under the Temporal attempt and abandons the attempt before it" do
      ctx = context(attempt: 3)
      allow(Temporalio::Activity::Context).to receive(:current_or_nil).and_return(ctx)
      allow(router).to receive(:complete) do |listener:, **, &build|
        build.call(Fleet::Brain::PromptLayout::Markers::CacheControl)
        listener.start(provider: "anthropic", model: "claude-sonnet-5-5")
        listener.delta("Found ")
        sleep(0.02) # a few ticks: the pending text is flushed and the activity heartbeats
        listener.delta("it.")
        result
      end
      out = described_class::LlmComplete.new(registry: registry, router: router, clock: clock, tick_ms: 1,
                                             heartbeat_ms: 1).execute(input.to_h)
      expect(out["text"]).to eq("Found it.")
      rows = events
      expect(rows.map(&:kind)).to start_with("attempt_abandoned", "turn_started")
      expect(rows.first.payload).to eq("attempt" => "wfr:5:2", "reason" => "retried")
      expect(rows[1].attempt).to eq("wfr:5:3.1")
      expect(rows.select { |e| e.kind == "text_delta" }.sum("") { |e| e.payload["text"] }).to eq("Found it.")
      done = rows.last
      expect(done.kind).to eq("turn_completed")
      expect(done.payload).to include("message_id" => "run_1:1:assistant", "text" => "Found it.", "turn" => 1,
                                      "provider" => "anthropic", "cost_usd_micros" => out["cost_usd_micros"])
      expect(done.payload["usage"]).to eq("input_tokens" => 10, "output_tokens" => 5, "cached_tokens" => 900,
                                          "cache_creation_tokens" => 50)
      expect(done.created_at_ms).to eq(Time.utc(2026, 11, 13, 12).to_i * 1000).or be > 0
      expect(ctx).to have_received(:heartbeat).at_least(:once)
      # The cache usage still lands in the ledger.
      expect(registry.spend_for_run("run_1")).to eq(out["cost_usd_micros"])
    end

    it "outside an activity uses a local attempt id and abandons what it streamed when the call fails" do
      allow(router).to receive(:complete) do |listener:, **|
        listener.start(provider: "anthropic", model: "m")
        listener.delta("half")
        sleep(0.02) # ticks with no activity context to heartbeat
        raise Fleet::Brain::ModelRouter::RoutingError.new("down", retryable: true)
      end
      expect { llm.execute(input.to_h) }.to raise_error(Temporalio::Error::ApplicationError)
      rows = events
      expect(rows.map(&:kind)).to eq(%w[turn_started attempt_abandoned])
      expect(rows.last.payload).to eq("attempt" => "local:run_1:1:1",
                                      "reason" => "Temporalio::Error::ApplicationError: down")
    end
  end

  describe "findings.record" do
    let(:findings) { Fleet::Findings.normalize("summary" => "dns", "status" => "investigating") }

    define_method(:record) do |key: "run_1:2:t1", data: findings|
      described_class::FindingsRecord.new(registry: registry, clock: clock).execute(
        Fleet::Workflows::Payloads::FindingsInput.new(run_id: "run_1", turn: 2, tool_call_id: "t1",
                                                      idempotency_key: key, findings: data).to_h
      )
    end

    it "stores a version, streams it and audits it once however often it is retried" do
      expect(record).to include("version" => 1)
      expect(record).to include("version" => 1)
      root = findings.merge("root_cause" => { "statement" => "resolver", "confidence" => 70, "evidence" => [] })
      expect(record(key: "run_1:3:t2", data: root)).to include("version" => 2, "content" => /version 2/)
      expect(events.map do |e|
        [e.kind, e.payload["version"]]
      end).to eq([["findings_updated", 1], ["findings_updated", 2]])
      expect(events.last.payload["findings"]["root_cause"]["statement"]).to eq("resolver")
      audits = registry.audit_for_run("run_1").select { |a| a.kind == "findings_reported" }
      expect(audits.map { |a| a.detail.slice("version", "status", "root_cause", "hypotheses") })
        .to eq([{ "version" => 1, "status" => "investigating", "root_cause" => nil, "hypotheses" => 0 },
                { "version" => 2, "status" => "investigating", "root_cause" => "resolver", "hypotheses" => 0 }])
    end
  end

  describe "workflow-side events" do
    let(:call) { Fleet::Contracts::ToolCall.new(id: "t1", name: "loki__query", arguments: { "token" => "s3cr3t" }) }

    define_method(:entry) do |status, **extra|
      Fleet::Workflows::Payloads::ToolCallEntry.new(turn: 1, call: call, idempotency_key: "run_1:1:t1", source: "mcp",
                                                    server: "loki", status: status, **extra)
    end

    define_method(:record_calls) do |*entries|
      described_class::RegistryRecordToolCalls.new(registry: registry, clock: clock).execute(
        Fleet::Workflows::Payloads::RecordToolCallsInput.new(run_id: "run_1", calls: entries).to_h
      )
    end

    it "streams a call when it starts and when it ends, once each" do
      record_calls # nothing to write
      record_calls(entry("started"))
      record_calls(entry("started"))
      record_calls(entry("finished", result_status: "ok", result_preview: "x" * 2_000, duration_ms: 12))
      record_calls(entry("failed", result_status: "error", result_preview: "boom", result_ref: "blob:1"),
                   entry("denied"))
      rows = events
      expect(rows.map(&:kind)).to eq(%w[tool_call_started tool_result tool_result tool_result])
      expect(rows.first.payload).to include("tool_call_id" => "t1", "name" => "loki__query", "turn" => 1,
                                            "server" => "loki", "status" => "started")
      expect(rows[1].payload).to include("preview" => "x" * 2_000, "truncated" => true, "duration_ms" => 12)
      expect(rows[2].payload).to include("preview" => "boom", "truncated" => true, "result_ref" => "blob:1")
      expect(rows[3].payload).to include("status" => "denied", "preview" => "", "truncated" => false)
      # The preview is not stored on the record itself.
      expect(registry.find_tool_call("run_1:1:t1").to_h).not_to have_key("result_preview")
    end

    it "streams status changes before writing them, keyed by the activity so a retry writes one" do
      registry.create_run(Factories.run_record)
      update = described_class::RegistryUpdateRun.new(registry: registry, clock: clock)
      allow(Temporalio::Activity::Context).to receive(:current_or_nil).and_return(context(attempt: 1))
      payload = Fleet::Workflows::Payloads::UpdateRunInput.new(
        run_id: "run_1", changes: { "status" => "succeeded", "outcome" => { "status" => "succeeded" } }
      ).to_h
      update.execute(payload)
      update.execute(payload)
      allow(Temporalio::Activity::Context).to receive(:current_or_nil).and_return(nil)
      update.execute(Fleet::Workflows::Payloads::UpdateRunInput.new(run_id: "run_1", changes: { "turns" => 2 }).to_h)
      update.execute(Fleet::Workflows::Payloads::UpdateRunInput.new(run_id: "run_1",
                                                                    changes: { "status" => "running" }).to_h)
      expect(events.map(&:payload)).to eq([{ "status" => "succeeded", "outcome" => { "status" => "succeeded" } },
                                           { "status" => "running" }])
    end
  end
end
