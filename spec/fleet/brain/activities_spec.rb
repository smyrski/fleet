# typed: false
# frozen_string_literal: true

# Activity scenarios check several registry side effects at once.
require "tmpdir"
require "fleet/brain"
require_relative "../../support/factories"

RSpec.describe Fleet::Brain::Activities do
  let(:registry) { Fleet::Registry::MemoryStore.new }
  let(:clock) { -> { Time.utc(2026, 10, 31, 12, 0, 0) } }
  let(:router) { Fleet::Brain::ModelRouter.new }
  let(:spec) { Factories.model_spec }
  let(:skill) { Fleet::Contracts::SkillRef.new(name: "runbook", description: "d", path: "skills/runbook.md") }

  # Stubs the router: lays the request out as it would for a provider taking the given cache
  # markers, records it, and returns the canned result.
  define_method(:stub_complete) do |returned, markers: Fleet::Brain::PromptLayout::Markers::CacheControl|
    requests = []
    allow(router).to receive(:complete) do |**, &build|
      requests << build.call(markers)
      returned
    end
    requests
  end

  define_method(:llm) do
    described_class::LlmComplete.new(registry: registry, router: router, clock: clock)
  end

  define_method(:message) do |text: "Checking.", tool_calls: nil, tokens: {}|
    RubyLLM::Message.new({ role: :assistant, content: text, tool_calls: tool_calls, input_tokens: 100,
                           output_tokens: 50, cached_tokens: 1_000, cache_creation_tokens: 200 }.merge(tokens))
  end

  define_method(:result) do |msg, provider: "anthropic", model: "claude-sonnet-5-5", info: nil|
    Fleet::Brain::ModelRouter::Result.new(message: msg, provider: provider, model: model,
                                          info: info || RubyLLM::Model::Info.default(model, provider), latency_ms: 42)
  end

  define_method(:seed_run) do |epoch: 0|
    registry.create_run(Factories.run_record(epoch: epoch))
    described_class::TranscriptInit.new(registry: registry, clock: clock).execute(
      Fleet::Workflows::Payloads::TranscriptInitInput.new(run_id: "run_1", system_prompt: "sys", task: "Triage",
                                                          trigger: Factories.trigger_event,
                                                          skills: [skill]).to_h
    )
  end

  describe "llm.complete" do
    let(:input) do
      Fleet::Contracts::LlmCompleteInput.new(run_id: "run_1", turn: 1, model: spec, tools: [Factories.tool_schema],
                                             budget_remaining_usd_micros: 4_500_000)
    end

    it "completes with the cached layout, appends the assistant turn, prices and records cost" do
      seed_run
      calls = { "t1" => RubyLLM::ToolCall.new(id: "t1", name: "loki__query", arguments: { q: "x" }),
                "t2" => RubyLLM::ToolCall.new(id: "t2", name: "finish", arguments: nil) }
      info = RubyLLM::Model::Info.new(id: "claude-sonnet-5-5", provider: "anthropic", context_window: 200_000)
      requests = stub_complete(result(message(tool_calls: calls), info: info))
      out = llm.execute(input.to_h)
      expect(out).to include("message_id" => "run_1:1:assistant", "text" => "Checking.", "stop_reason" => "tool_use",
                             "model_used" => "claude-sonnet-5-5", "provider" => "anthropic",
                             "context_window" => 200_000)
      expect(out["tool_calls"]).to eq([{ "id" => "t1", "name" => "loki__query", "arguments" => { "q" => "x" } },
                                       { "id" => "t2", "name" => "finish", "arguments" => {} }])
      expect(out["usage"]).to eq({ "input_tokens" => 100, "output_tokens" => 50, "cached_tokens" => 1_000,
                                   "cache_creation_tokens" => 200 })
      # table rates for claude-sonnet-5-5: 100*2 + 1000*0.2 + 200*2.5 + 50*10 = 1400 micro-dollars
      expect(out["cost_usd_micros"]).to eq(1400)
      expect(requests.size).to eq(1)
      request = requests.first
      expect(request.tools.keys).to eq([:loki__query])
      expect(request.tool_choice).to be_nil
      # One prompt-cache key per agent version, so runs of the same version share it.
      run = registry.get_run("run_1")
      digest = Digest::SHA256.hexdigest("#{run.agent.team}/#{run.agent.name}@#{run.bundle_hash}")
      expect(request.cache_key).to eq("fleet-#{digest[0, 32]}")
      expect(request.messages.map(&:role)).to eq(%i[system user user])
      expect(request.messages.last.content).to include("budget remaining=$4.50", "Call the finish tool")
      expect(request.messages[0].content).to be_a(RubyLLM::Content::Raw)
      appended = registry.messages("run_1").last
      expect(appended.to_h).to include("id" => "run_1:1:assistant", "role" => "assistant", "seq" => 2)
      expect(appended.tool_calls.map(&:name)).to eq(%w[loki__query finish])
      expect(registry.spend_for_run("run_1")).to eq(1400)
      expect(registry.audit_for_run("run_1")).to eq([])
    end

    it "keeps the tools but forbids calls on the final turn, and sends plain messages without cache markers" do
      seed_run(epoch: 2)
      stray = { "t9" => RubyLLM::ToolCall.new(id: "t9", name: "loki__query", arguments: {}) }
      requests = stub_complete(result(message(text: "Summary.", tool_calls: stray), provider: "openai", model: "gpt-5"),
                               markers: Fleet::Brain::PromptLayout::Markers::None)
      final = Fleet::Contracts::LlmCompleteInput.from_hash(input.to_h.merge("no_tools_final_turn" => true))
      out = llm.execute(final.to_h)
      # A call the provider makes anyway is dropped: the run is ending.
      expect(out).to include("stop_reason" => "end_turn", "cost_usd_micros" => 0, "tool_calls" => [])
      expect(registry.messages("run_1", epoch: 2).last.tool_calls).to eq([])
      expect(requests.size).to eq(1)
      request = requests.first
      expect(request.tools.keys).to eq([:loki__query])
      expect(request.tools[:loki__query].provider_params).to eq({})
      expect(request.tool_choice).to eq(:none)
      expect(request.messages[0].content).to eq("sys")
      expect(request.messages.last.content).to include("Tools are disabled")
      expect(registry.messages("run_1", epoch: 2).map(&:seq)).to eq([0, 1, 2])
    end

    it "copes with an unknown run" do
      stub_complete(result(message))
      out = llm.execute(input.to_h)
      expect(out["cost_usd_micros"]).to eq(1400)
      expect(registry.messages("run_1").map(&:seq)).to eq([0])
      expect(registry.spend_for_run("run_1")).to eq(1400)
    end

    it "maps routing errors onto Temporal application errors" do
      seed_run
      allow(router).to receive(:complete)
        .and_raise(Fleet::Brain::ModelRouter::RoutingError.new("bad", retryable: false))
      expect { llm.execute(input.to_h) }
        .to raise_error(Temporalio::Error::ApplicationError) { |e| expect(e.non_retryable).to be(true) }
      allow(router).to receive(:complete)
        .and_raise(Fleet::Brain::ModelRouter::RoutingError.new("down", retryable: true))
      expect { llm.execute(input.to_h) }
        .to raise_error(Temporalio::Error::ApplicationError) { |e| expect(e.non_retryable).to be(false) }
      allow(router).to receive(:complete)
        .and_raise(Fleet::Brain::ModelRouter::ContextLengthError.new("prompt is too long", retryable: false))
      expect { llm.execute(input.to_h) }.to raise_error(Temporalio::Error::ApplicationError) { |e|
        expect([e.type, e.non_retryable]).to eq([Fleet::Workflows::ActivityCatalog::CONTEXT_LENGTH_ERROR, true])
      }
    end
  end

  describe "transcript activities" do
    it "initialises the system and trigger messages" do
      seed_run
      rows = registry.messages("run_1")
      expect(rows.map { |r| [r.seq, r.role] }).to eq([[0, "system"], [1, "user"]])
      expect(rows[1].content).to include("Task: Triage", "Trigger source: api", '"text": "hello"', "Skills available")
    end

    it "builds a minimal first message without task or skills" do
      described_class::TranscriptInit.new(registry: registry, clock: clock).execute(
        Fleet::Workflows::Payloads::TranscriptInitInput.new(run_id: "run_2", system_prompt: "sys",
                                                            trigger: Factories.trigger_event).to_h
      )
      text = registry.messages("run_2")[1].content
      expect(text).not_to include("Task:", "Skills available")
      expect(text).to start_with("Trigger source: api")
      expect(registry.audit_for_run("run_2")).to be_empty # started trusted: nothing to audit
    end

    # ADR-0012: the taint a run starts with is its audit trail's `taint.start` event, once.
    it "records the taint the run starts with once, naming the trigger" do
      init = described_class::TranscriptInit.new(registry: registry, clock: clock)
      payload = Fleet::Workflows::Payloads::TranscriptInitInput.new(
        run_id: "run_3", system_prompt: "sys", trigger: Factories.trigger_event(source: "queue", id: "evt_q"),
        trust: "suspicious", tainted_by: ["trigger: queue event evt_q"]
      ).to_h
      2.times { init.execute(payload) }
      events = registry.audit_for_run("run_3")
      expect(events.map { |e| [e.kind, e.actor] }).to eq([["taint.start", "platform"]])
      expect(events.first.detail).to eq("trust" => "suspicious", "tainted_by" => ["trigger: queue event evt_q"],
                                        "source" => "queue", "event_id" => "evt_q")
    end

    it "appends entries with consecutive sequence numbers" do
      seed_run
      entries = [Fleet::Workflows::Payloads::TranscriptEntry.new(id: "r1", role: "tool", content: "42",
                                                                 tool_call_id: "t1"),
                 Fleet::Workflows::Payloads::TranscriptEntry.new(id: "u1", role: "user", content: "bob: hi")]
      described_class::TranscriptAppend.new(registry: registry, clock: clock).execute(
        Fleet::Workflows::Payloads::TranscriptAppendInput.new(run_id: "run_1", entries: entries).to_h
      )
      expect(registry.messages("run_1").map { |r| [r.seq, r.id] }).to eq([[0, "run_1:system"], [1, "run_1:trigger"],
                                                                          [2, "r1"], [3, "u1"]])
    end

    it "loads skills from an extracted file bundle and rejects anything else" do
      activity = described_class::TranscriptLoadSkill.new(registry: registry, clock: clock)
      Dir.mktmpdir do |dir|
        FileUtils.mkdir_p(File.join(dir, "skills"))
        File.write(File.join(dir, "skills", "runbook.md"), "# Runbook")
        payload = Fleet::Workflows::Payloads::LoadSkillInput.new(run_id: "run_1", bundle_uri: "file://#{dir}",
                                                                 skill: skill)
        expect(activity.execute(payload.to_h)).to eq({ "content" => "# Runbook", "found" => true })
        missing = payload.to_h.merge("skill" => skill.to_h.merge("path" => "skills/nope.md"))
        expect { activity.execute(missing) }.to raise_error(Temporalio::Error::ApplicationError, /not found/)
        escape = payload.to_h.merge("skill" => skill.to_h.merge("path" => "../etc/passwd"))
        expect { activity.execute(escape) }.to raise_error(Temporalio::Error::ApplicationError, /escapes/)
        remote = payload.to_h.merge("bundle_uri" => "s3://bucket/bundle.tar")
        expect { activity.execute(remote) }.to raise_error(Temporalio::Error::ApplicationError, %r{file://})
      end
    end
  end

  describe "memory" do
    it "stores values as audited blobs and reads them back by key" do
      set = described_class::MemorySet.new(registry: registry, clock: clock)
      get = described_class::MemoryGet.new(registry: registry, clock: clock)
      base = { run_id: "run_1", agent: Factories.agent_ref, key: "last_incident" }
      input = ->(op, value = nil) { Fleet::Workflows::Payloads::MemoryInput.new(op: op, value: value, **base).to_h }
      expect(get.execute(input.call("get"))).to eq({ "content" => "", "found" => false })
      expect(set.execute(input.call("set",
                                    "INC-1"))).to eq({ "content" => 'stored "last_incident" (5 bytes)',
                                                       "found" => true })
      set.execute(input.call("set", "INC-2"))
      expect(get.execute(input.call("get"))).to eq({ "content" => "INC-2", "found" => true })
      expect(registry.audit_for_run("memory:payments/k8s-alert-triage:last_incident").map(&:kind)).to eq(%w[memory_set
                                                                                                            memory_set])
      expect(registry.audit_for_run("run_1").map(&:kind)).to eq(%w[memory_write memory_write])
    end
  end

  describe "registry activities" do
    it "updates runs and stamps finished_at on terminal statuses" do
      registry.create_run(Factories.run_record)
      update = described_class::RegistryUpdateRun.new(registry: registry, clock: clock)
      registry.reserve_quota(agent: Factories.agent_ref, run_id: "run_1", amount_usd_micros: 5_000_000,
                             daily_cap_micros: nil, monthly_cap_micros: nil, now: "2026-10-31T00:00:00Z")
      registry.record_cost(Fleet::Registry::CostRecord.new(run_id: "run_2", turn: 1, agent: Factories.agent_ref,
                                                           root_run_id: "run_1", provider: "anthropic", model: "m",
                                                           usage: Fleet::Contracts::Usage.new, cost_usd_micros: 500_000,
                                                           created_at: "2026-10-31T00:00:00Z"))
      usage = -> { registry.quota_usage(agent: Factories.agent_ref, now: "2026-10-31T12:00:00Z").to_h }
      update.execute(Fleet::Workflows::Payloads::UpdateRunInput.new(run_id: "run_1", changes: { "turns" => 3 }).to_h)
      expect(registry.get_run("run_1").finished_at).to be_nil
      expect(usage.call).to include("daily_usd_micros" => 5_000_000, "reserved_usd_micros" => 5_000_000)
      update.execute(Fleet::Workflows::Payloads::UpdateRunInput.new(run_id: "run_1",
                                                                    changes: { "status" => "succeeded" }).to_h)
      expect(registry.get_run("run_1").to_h).to include("status" => "succeeded",
                                                        "finished_at" => "2026-10-31T12:00:00Z",
                                                        "turns" => 3)
      # settled to the subagent's spend
      expect(usage.call).to include("daily_usd_micros" => 500_000, "reserved_usd_micros" => 0)
      expect { update.execute(Fleet::Workflows::Payloads::UpdateRunInput.new(run_id: "nope").to_h) }
        .to raise_error(Temporalio::Error::ApplicationError, /unknown run/)
    end

    it "records audit events and cost rows" do
      described_class::RegistryRecordAudit.new(registry: registry, clock: clock).execute(
        Fleet::Workflows::Payloads::RecordAuditInput.new(run_id: "run_1", kind: "approval_decided", actor: "alice",
                                                         detail: { "approved" => true }).to_h
      )
      expect(registry.audit_for_run("run_1").first.to_h).to include("kind" => "approval_decided", "actor" => "alice",
                                                                    "created_at" => "2026-10-31T12:00:00Z")
      described_class::CostRecord.new(registry: registry, clock: clock).execute(
        Fleet::Workflows::Payloads::CostRecordInput.new(run_id: "run_1", turn: 9, agent: Factories.agent_ref,
                                                        root_run_id: "run_0", provider: "sandbox", model: "cpu",
                                                        usage: Fleet::Contracts::Usage.new,
                                                        cost_usd_micros: 250_000).to_h
      )
      expect(registry.spend_for_run("run_1")).to eq(250_000)
    end
  end

  it "instantiates every brain activity" do
    names = described_class.all(registry: registry, router: router).map do |a|
      a.class._activity_definition_details[:activity_name]
    end
    expect(names).to match_array(Fleet::Workflows::ActivityCatalog::BRAIN_ACTIVITIES)
  end
end
