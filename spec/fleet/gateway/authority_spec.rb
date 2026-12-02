# typed: false
# frozen_string_literal: true

require "stringio"
require "fleet/gateway/authority"
require "support/factories"
require "support/recording_sink"

# The consult shape is OpenAPPA v0.38.1's (appa-runtime/src/consult.rs; ADR-0008 appendix).
RSpec.describe Fleet::Gateway::Authority do
  let(:store) { Fleet::Registry::MemoryStore.new }
  let(:clock) { { now: Time.utc(2026, 11, 1) } }
  let(:sink) { RecordingSink.new } # what the authority posts
  let(:log) { StringIO.new }
  let(:signals) { [] }
  let(:authority) { build(Fleet::Control::Notifier.new(sink: sink)) }
  let(:body) do
    { "version" => 1, "kind" => "authority", "name" => "fleet-approval",
      "declaration" => { "hint" => "Ask the approvers.",
                         "permits" => { "trust_below" => "trusted", "effects_containing" => [], "attention" => [] } },
      "artifact" => { "tool" => "host/kagent/post_message", "arguments" => { "text" => "hi", "a" => [{ "z" => 1 }] },
                      "requirements" => [{ "kind" => "trust", "required" => "trusted" },
                                         { "kind" => "audience", "required" => %w[internal @oncall] }] } }
  end
  let(:call_id) { described_class.call_id("post_message", { "text" => "hi", "a" => [{ "z" => 1 }] }) }
  let(:own_id) { "run_1:appa:#{call_id}" }

  define_method(:build) do |notifier, signal: lambda { |run_id, payload|
    signals << [run_id, payload]
    true
  }|
    described_class.new(store: store, notifier: notifier, logger: Logger.new(log), signal: signal,
                        now: -> { clock[:now] })
  end

  before { store.create_run(Factories.run_record(run_id: "run_1")) }

  define_method(:decision) do |id, approved, note: nil|
    { "request_id" => id, "approved" => approved, "approver" => "u1", "note" => note }
  end

  define_method(:parse) { |overrides = {}| described_class.parse(body.merge(overrides), "run_1") }

  define_method(:register_plan) do |plan|
    store.register_agent_version(Fleet::Registry::AgentVersionRecord.new(
                                   team: "payments", name: "k8s-alert-triage", bundle_hash: "sha256:abc",
                                   bundle_uri: "file:///b", plan: plan, created_at: "2026-11-01T00:00:00Z"
                                 ))
  end

  # The workflow recorded the same call, arguments in another key order.
  define_method(:workflow_approval) do |decided: nil, arguments: { "a" => [{ "z" => 1 }], "text" => "hi" }|
    call = Fleet::Contracts::ToolCall.new(id: "c1", name: "post_message", arguments: arguments)
    req = Fleet::Contracts::ApprovalRequest.new(id: "run_1:3:c1", run_id: "run_1", turn: 3, reason: "write",
                                                call: call, expires_at: "2026-11-01T00:30:00Z")
    dec = decided.nil? ? nil : Fleet::Contracts::ApprovalDecision.from_hash(decision("run_1:3:c1", decided))
    store.record_approval(Fleet::Registry::ApprovalRecord.new(request: req, decision: dec,
                                                              created_at: "2026-11-01T00:00:00Z"))
  end

  describe ".parse" do
    it "reads the consult for the token's run and maps the canonical tool to Fleet's name" do
      request = parse
      expect([request.authority, request.run_id]).to eq(%w[fleet-approval run_1])
      expect(request.call.to_h).to eq("id" => call_id, "name" => "post_message",
                                      "arguments" => { "text" => "hi", "a" => [{ "z" => 1 }] })
      expect(call_id).to match(/\Aappa_\h{16}\z/)
      expect(request.explanation).to eq("needs trusted data; shares with internal, @oncall")
      other = parse("artifact" => { "tool" => "mcp/loki/query", "arguments" => "x",
                                    "requirements" => [{ "kind" => "effect", "excludes" => "egress" },
                                                       { "kind" => "attention", "mark" => "sre" },
                                                       { "kind" => "audience", "required" => "public" },
                                                       { "kind" => "other" }, "junk"] })
      expect([other.call.name, other.call.arguments]).to eq(["loki__query", {}])
      expect(other.explanation).to eq("repeats egress; needs sre; shares with public")
    end

    it "rejects anything but a version 1 authority consult naming a Fleet tool" do
      [{ "version" => 2 }, { "kind" => "sanitizer" }, { "artifact" => [] }].each do |bad|
        expect { parse(bad) }.to raise_error(Fleet::Gateway::HttpError, /expected an OpenAPPA authority consult/)
      end
      expect { parse("artifact" => { "tool" => "host/claude-code/Bash" }) }
        .to raise_error(Fleet::Gateway::HttpError, %r{names no Fleet tool: "host/claude-code/Bash"})
    end

    it "derives the same call id however the arguments are keyed" do
      expect(described_class.call_id("t", { b: 1, "a" => { "d" => 2, c: 3 } }))
        .to eq(described_class.call_id("t", { "a" => { "c" => 3, "d" => 2 }, "b" => 1 }))
    end
  end

  it "answers at once from the approval the workflow already decided, posting nothing" do
    workflow_approval(decided: true)
    answer = authority.decide(parse)
    expect([answer.status, answer.pending?]).to eq([200, false])
    expect(answer.to_wire).to eq("version" => 1, "answer" => { "ruling" => "approve", "reason" => "approved by u1" })
    expect(answer.request_id).to eq("run_1:3:c1")
    expect(sink.messages).to eq([])
  end

  it "answers pending at once for an undecided workflow approval, without opening another" do
    workflow_approval
    answer = authority.decide(parse)
    expect([answer.status, answer.ruling, answer.request_id]).to eq([409, nil, "run_1:3:c1"])
    expect(answer.to_wire).to eq("error" => "approval run_1:3:c1 awaits a decision", "request_id" => "run_1:3:c1")
    expect(store.approvals_for_run("run_1").size).to eq(1)
    expect(sink.messages).to eq([])
  end

  it "opens its own request when no approval matches the tool and arguments, and answers pending at once" do
    workflow_approval(arguments: { "text" => "something else" })
    answer = authority.decide(parse)
    expect([answer.status, answer.request_id]).to eq([409, own_id])
    record = store.find_approval(own_id)
    expect(record.request.reason)
      .to eq("OpenAPPA asks the fleet-approval authority: needs trusted data; shares with internal, @oncall")
    expect(record.request.call.id).to eq(call_id)
    # No plan registered: the default approval timeout.
    expect(record.request.expires_at).to eq("2026-11-01T00:30:00Z")
    expect(store.audit_for_run("run_1").map(&:kind)).to eq(["approval.requested"])
    expect(sink.messages.map(&:to_h)).to eq([Fleet::Control::Notifier::Message.approval(record.request).to_h])
    bare = authority.decide(parse("artifact" => body["artifact"].merge("arguments" => {}, "requirements" => [])))
    expect(store.find_approval(bare.request_id).request.reason).to eq("OpenAPPA asks the fleet-approval authority")
  end

  it "opens its request in the workflow's shape: the run's turn, the plan's approvers, channel and timeout" do
    store.update_run("run_1", turns: 4)
    register_plan(Factories.run_plan(
                    tools: [Factories.tool_schema(name: "post_message", source: "builtin", risk: "write")],
                    approvals: Fleet::Contracts::ApprovalSpec.new(approvers: ["@oncall"], timeout_seconds: 120),
                    output_channel: "#ops"
                  ))
    authority.decide(parse)
    request = store.find_approval(own_id).request
    expect([request.turn, request.approvers, request.channel, request.credential, request.expires_at])
      .to eq([4, ["@oncall"], "#ops", nil, "2026-11-01T00:02:00Z"])
    requested = store.audit_for_run("run_1").find { |e| e.kind == "approval.requested" }
    expect(requested.actor).to eq("platform")
    expect(requested.detail).to eq("request_id" => own_id, "call" => request.call.to_h, "credential" => nil,
                                   "risk" => "write", "sink" => "slack", "duplicate" => false, "source" => "appa",
                                   "tainted_by" => [])
  end

  # Design §16 "Taint escalation": the runtime asked because the run's trust fell; the
  # request names the inputs that lowered it, replayed from the run's recorded calls.
  it "names the untrusted inputs that left the run short of trust" do
    taint = Fleet::Contracts::TaintSpec.new(trust_chain: %w[suspicious trusted],
                                            lowers: { "loki__query" => "suspicious" })
    register_plan(Factories.run_plan(tools: [Factories.tool_schema(name: "post_message", source: "builtin")],
                                     taint: taint))
    record = lambda do |key, turn, name, status|
      store.record_tool_call(Fleet::Registry::ToolCallRecord.new(
                               run_id: "run_1", turn: turn, idempotency_key: key, status: status,
                               call: Fleet::Contracts::ToolCall.new(id: key, name: name, arguments: { "q" => key }),
                               created_at: "2026-11-01T00:00:00Z"
                             ))
    end
    [["b", 2, "loki__query", "finished"], ["a", 1, "loki__query", "denied"], ["c", 1, "post_message", "finished"],
     ["d", 3, "loki__query", "finished"]].each { |args| record.call(*args) }
    authority.decide(parse)
    request = store.find_approval(own_id).request
    inputs = ['turn 2: loki__query {"q":"b"}', 'turn 3: loki__query {"q":"d"}']
    expect(request.tainted_by).to eq(inputs)
    expect(request.reason).to eq("OpenAPPA asks the fleet-approval authority: needs trusted data; shares with " \
                                 "internal, @oncall; the run read untrusted input (#{inputs.join('; ')})")
    expect(store.audit_for_run("run_1").find { |e| e.kind == "approval.requested" }.detail["tainted_by"])
      .to eq(inputs)
    audience = authority.decide(parse("artifact" => body["artifact"].merge(
      "arguments" => {}, "requirements" => [{ "kind" => "audience", "required" => "public" }]
    )))
    expect(store.find_approval(audience.request_id).request.tainted_by).to eq([])
  end

  # ADR-0012: the run started untrusted, so its trigger (the `taint.start` audit event) is
  # the first input named, even before any call read anything.
  it "names the trigger the run started untrusted with, then the recorded reads" do
    taint = Fleet::Contracts::TaintSpec.new(trust_chain: %w[suspicious trusted], start: "suspicious",
                                            lowers: { "loki__query" => "suspicious" })
    register_plan(Factories.run_plan(tools: [Factories.tool_schema(name: "post_message", source: "builtin")],
                                     taint: taint))
    store.record_audit(Fleet::Registry::AuditEvent.new(
                         run_id: "run_1", kind: "taint.start", created_at: "2026-11-01T00:00:00Z",
                         detail: { "trust" => "suspicious", "tainted_by" => ["trigger: alertmanager event evt_7"],
                                   "source" => "alertmanager", "event_id" => "evt_7" }
                       ))
    authority.decide(parse)
    request = store.find_approval(own_id).request
    expect(request.tainted_by).to eq(["trigger: alertmanager event evt_7"])
    expect(request.reason).to end_with("the run read untrusted input (trigger: alertmanager event evt_7)")
  end

  it "names the credential the call will run with: a tool service's write binding for a write tool" do
    register_plan(Factories.run_plan(
                    tools: [Factories.tool_schema(name: "k8s__rollout_undo", source: "mcp", server: "k8s",
                                                  risk: "write")],
                    mcp_servers: [Fleet::Contracts::McpServerSpec.new(name: "k8s", transport: "streamable",
                                                                      service: true, credentials: ["kube-ro"],
                                                                      write_credentials: ["kube-rollback"])]
                  ))
    consult = parse("artifact" => { "tool" => "mcp/k8s/rollout_undo",
                                    "arguments" => { "name" => "api" }, "requirements" => [] })
    answer = authority.decide(consult)
    expect(store.find_approval(answer.request_id).request.credential).to eq("kube-rollback")
    requested = store.audit_for_run("run_1").find { |e| e.kind == "approval.requested" }
    expect(requested.detail["credential"]).to eq("kube-rollback")
    expect(sink.messages.first.text).to include("using credential kube-rollback")
  end

  it "answers a repeated consult from the same request: renewed once expired, never posted twice" do
    client = instance_double(Fleet::Control::Slack::Client)
    allow(client).to receive(:post_message).and_return({ "channel" => "C1", "ts" => "1.1" })
    slack = Fleet::Control::Notifier::SlackSink.new(client: client, store: store)
    authority = build(Fleet::Control::Notifier.new(sink: slack))
    store.update_run("run_1", turns: 1)
    register_plan(Factories.run_plan(output_channel: "#ops",
                                     approvals: Fleet::Contracts::ApprovalSpec.new(timeout_seconds: 5)))
    expect(authority.decide(parse).status).to eq(409)
    first = store.find_approval(own_id)

    clock[:now] = Time.utc(2026, 11, 1, 0, 0, 3) # still before the expiry: left as it is
    expect(authority.decide(parse).request_id).to eq(own_id)
    expect(store.find_approval(own_id).request.expires_at).to eq("2026-11-01T00:00:05Z")

    clock[:now] = Time.utc(2026, 11, 1, 0, 1)
    expect(authority.decide(parse).status).to eq(409)
    renewed = store.find_approval(own_id)
    expect(renewed.request.expires_at).to eq("2026-11-01T00:01:05Z")
    expect([renewed.created_at, renewed.decision]).to eq([first.created_at, nil])
    expect(client).to have_received(:post_message).once
    expect(store.audit_for_run("run_1").map(&:kind).grep(/approval/)).to eq(["approval.requested"])

    authority.record_decision("run_1", decision(own_id, true))
    clock[:now] = Time.utc(2026, 11, 1, 1)
    expect(authority.decide(parse).ruling).to eq("approve")
    expect(store.find_approval(own_id).request.expires_at).to eq("2026-11-01T00:01:05Z")
  end

  it "keeps a decision recorded in the instant an expired request is renewed, and answers from it" do
    authority.decide(parse)
    clock[:now] = Time.utc(2026, 11, 2)
    allow(store).to receive(:renew_approval).and_wrap_original do |original, request|
      store.decide_approval(Fleet::Contracts::ApprovalDecision.new(request_id: own_id, approved: false,
                                                                   approver: "cli", note: "raced"))
      original.call(request)
    end
    answer = authority.decide(parse)
    expect(answer.to_wire["answer"]).to eq("ruling" => "deny", "reason" => "denied by cli: raced")
    expect(store.find_approval(own_id).request.expires_at).to eq("2026-11-01T00:30:00Z")
  end

  it "still opens the request when the approval message cannot be posted" do
    sink.failure = Fleet::Control::Slack::Client::Error.new("chat.postMessage: nope")
    expect(authority.decide(parse).status).to eq(409)
    requested = store.audit_for_run("run_1").find { |e| e.kind == "approval.requested" }
    expect(requested.detail["sink"]).to be_nil
    expect(log.string).to include("appa authority could not post approval #{own_id}: " \
                                  "Fleet::Control::Slack::Client::Error: chat.postMessage: nope")
  end

  it "takes the plan's approval channel over its output channel, and opens without a plan at all" do
    register_plan(Factories.run_plan(approvals: Fleet::Contracts::ApprovalSpec.new(channel: "#approvals"),
                                     output_channel: "#ops"))
    authority.decide(parse)
    expect(store.find_approval(own_id).request.channel).to eq("#approvals")
    expect(store.audit_for_run("run_1").first.detail["risk"]).to be_nil

    store.create_run(Factories.run_record(run_id: "run_2", bundle_hash: "sha256:gone"))
    orphan = authority.decide(described_class.parse(body, "run_2"))
    request = store.find_approval(orphan.request_id).request
    expect([request.approvers, request.channel, request.turn]).to eq([[], nil, 0])
  end

  it "refuses unknown authorities and runs" do
    expect { authority.decide(parse("name" => "x")) }
      .to raise_error(Fleet::Gateway::HttpError, "unknown authority x")
    expect { authority.decide(described_class.parse(body, "run_x")) }
      .to raise_error(Fleet::Gateway::HttpError, "unknown run run_x") { |e| expect(e.status).to eq(404) }
  end

  describe "#record_decision" do
    before { authority.decide(parse) }

    it "records a decision once, idempotently, signals the run's workflow, and refuses a conflicting one" do
      first = authority.record_decision("run_1", decision(own_id, true))
      expect(first.approved).to be(true)
      expect(signals).to eq([["run_1", first.to_h]])
      expect(log.string).to include("appa authority decision #{own_id} signaled to the run: true")
      expect(authority.record_decision("run_1", decision(own_id, true)).to_h).to eq(first.to_h)
      expect(signals.size).to eq(1)
      expect(store.audit_for_run("run_1").map(&:kind)).to eq(%w[approval.requested approval.decided])
      expect { authority.record_decision("run_1", decision(own_id, false)) }
        .to raise_error(Fleet::Gateway::HttpError, "approval #{own_id} already decided by u1") { |e|
          expect(e.status).to eq(409)
        }
    end

    it "refuses malformed decisions and unknown or foreign requests" do
      expect { authority.record_decision("run_1", { "request_id" => own_id }) }
        .to raise_error(Fleet::Gateway::HttpError, /needs request_id, approved and approver/)
      expect { authority.record_decision("run_1", decision("run_1:appa:zz", true)) }
        .to raise_error(Fleet::Gateway::HttpError, "unknown approval run_1:appa:zz")
      expect { authority.record_decision("run_2", decision(own_id, true)) }
        .to raise_error(Fleet::Gateway::HttpError, "unknown approval #{own_id}")
    end

    it "keeps the decision when the signal fails, and signals nothing without a signaler" do
      failing = build(Fleet::Control::Notifier.new(sink: sink), signal: ->(_r, _p) { raise "temporal down" })
      failing.record_decision("run_1", decision(own_id, true))
      expect(store.find_approval(own_id).decision.approved).to be(true)
      expect(log.string).to include("appa authority could not signal #{own_id}: RuntimeError: temporal down")

      silent = described_class.new(store: store, notifier: Fleet::Control::Notifier.new(sink: sink))
      other = silent.decide(parse("artifact" => body["artifact"].merge("arguments" => { "text" => "other" })))
      expect(silent.record_decision("run_1", decision(other.request_id, false)).approved).to be(false)
      expect(log.string).not_to include("decision #{other.request_id} signaled")
    end

    it "refuses a decision when the conditional write lands nothing" do
      allow(store).to receive(:decide_approval).and_return(false)
      expect { authority.record_decision("run_1", decision(own_id, true)) }
        .to raise_error(Fleet::Gateway::HttpError, "approval #{own_id} already decided by ")
    end
  end

  it "knows which request ids it owns" do
    expect([described_class.owns?("r:appa:c"), described_class.owns?("r:1:c"), described_class.owns?("")])
      .to eq([true, false, false])
  end

  it "uses the wall clock and a stderr logger by default" do
    quiet = Fleet::Control::Notifier.new(sink: Fleet::Control::Notifier::LoggerSink.new(logger: Logger.new(nil)))
    expect(described_class.new(store: store, notifier: quiet).decide(parse).status).to eq(409)
  end
end
