# typed: false
# frozen_string_literal: true

require "stringio"
require "fleet/control/activities"
require "fleet/workflows/payloads"
require "support/factories"

# Plain RSpec, not String#exclude? (ActiveSupport), so the file passes on its own.
RSpec::Matchers.define_negated_matcher :exclude, :include

RSpec.describe Fleet::Control::RegistryActivity do
  let(:store) { Fleet::Registry::MemoryStore.new }
  let(:log) { StringIO.new }
  let(:notifier) { Fleet::Control::Notifier.new(sink: Fleet::Control::Notifier::LoggerSink.new(logger: Logger.new(log))) }
  let(:clock) { -> { Time.utc(2026, 10, 31, 1) } }

  define_method(:activity_name) do |activity|
    Temporalio::Activity::Definition::Info.from_activity(activity).name
  end

  describe Fleet::Control::NotifyActivity do
    subject(:activity) { described_class.new(store: store, notifier: notifier, clock: clock) }

    it "delivers through the sink and audits the delivery" do
      expect(activity_name(activity)).to eq("notify.message")
      out = activity.execute("run_id" => "run_1", "channel" => "#ops", "text" => "done", "kind" => "final")
      expect(out).to eq("run_id" => "run_1", "delivered" => true, "sink" => "logger")
      expect(log.string).to include("[run_1] final -> #ops: done")
      event = store.audit_for_run("run_1").first
      expect(event.kind).to eq("notify.message")
      expect(event.detail).to include("kind" => "final", "sink" => "logger", "text" => "done")
      expect(event.created_at).to eq("2026-10-31T01:00:00Z")
    end

    it "defaults to a logger notifier" do
      expect { described_class.new(store: store).execute("run_id" => "r", "text" => "t") }.to output(/t/).to_stdout
    end
  end

  describe Fleet::Control::ApprovalRequestActivity do
    subject(:activity) { described_class.new(store: store, notifier: notifier, clock: clock) }

    let(:request) do
      Fleet::Contracts::ApprovalRequest.new(
        id: "apr_1", run_id: "run_1", turn: 3, reason: "needs to scale",
        call: Fleet::Contracts::ToolCall.new(id: "c1", name: "kubectl__scale", arguments: { "replicas" => 3 }),
        credential: "k8s-prod", approvers: ["@oncall"], channel: "#approvals", expires_at: "2026-10-31T02:00:00Z"
      )
    end

    it "persists the request and notifies approvers with the id and exact call" do
      expect(activity_name(activity)).to eq("approval.request")
      input = { "request" => request.to_h, "tool_name" => "kubectl__scale", "risk" => "write" }
      expect(activity.execute(input)).to eq("request_id" => "apr_1")
      expect(store.find_approval("apr_1").request.to_h).to eq(request.to_h)
      expect(store.find_approval("apr_1").decision).to be_nil
      expect(log.string).to include('kubectl__scale({"replicas":3}) using credential k8s-prod')
        .and include("Approvers: @oncall").and include("fleet approve apr_1").and include("-> #approvals")
      expect(store.audit_for_run("run_1").first.detail)
        .to include("request_id" => "apr_1", "risk" => "write", "duplicate" => false)
    end

    it "accepts the workflow's ApprovalRequestInput envelope" do
      envelope = Fleet::Workflows::Payloads::ApprovalRequestInput.new(request: request, tool_name: "kubectl__scale",
                                                                      risk: "write")
      expect(activity.execute(envelope.to_h)).to eq("request_id" => "apr_1")
      expect(store.find_approval("apr_1").request.to_h).to eq(request.to_h)
    end

    it "keeps an existing record (and its decision) on retry and flags the duplicate" do
      decision = Fleet::Contracts::ApprovalDecision.new(request_id: "apr_1", approved: true, approver: "u1")
      store.record_approval(Fleet::Registry::ApprovalRecord.new(request: request, decision: decision, created_at: "x"))
      bare = Fleet::Contracts::ApprovalRequest.from_hash(request.to_h.merge("approvers" => [], "credential" => nil))
      activity.execute("request" => bare.to_h)
      expect(store.find_approval("apr_1").decision.to_h).to eq(decision.to_h)
      expect(store.audit_for_run("run_1").first.detail["duplicate"]).to be(true)
      expect(log.string).to include("Approvers: any approver").and(exclude("using credential"))
    end
  end

  describe Fleet::Control::ApprovalDecisionActivity do
    subject(:activity) { described_class.new(store: store, notifier: notifier, clock: clock) }

    let(:request) do
      Fleet::Contracts::ApprovalRequest.new(id: "apr_1", run_id: "run_1", turn: 1, reason: "r", expires_at: "e",
                                            call: Fleet::Contracts::ToolCall.new(id: "c", name: "t"))
    end
    let(:decision) { Fleet::Contracts::ApprovalDecision.new(request_id: "apr_1", approved: false, approver: "u2") }

    before { store.record_approval(Fleet::Registry::ApprovalRecord.new(request: request, created_at: "c")) }

    it "records the decision with the approver as actor" do
      expect(activity_name(activity)).to eq("approval.record_decision")
      expect(activity.execute(decision.to_h)).to eq("request_id" => "apr_1", "approved" => false, "recorded" => true)
      expect(store.find_approval("apr_1").decision.to_h).to eq(decision.to_h)
      event = store.audit_for_run("run_1").first
      expect(event.kind).to eq("approval.decided")
      expect(event.actor).to eq("u2")
    end

    describe "the approved call's single-use token" do
      let(:approved_call) do
        { "call" => { "id" => "c", "name" => "k8s__scale", "arguments" => { "replicas" => 2, "ns" => "p" } },
          "tool" => "scale", "pinned" => ["ns"], "expires_in_seconds" => 600 }
      end
      let(:granted) { decision.to_h.merge("approved" => true, "approver" => "u2", "approved_call" => approved_call) }

      it "issues one for a granted approval, bound to the call, and audits only that it did" do
        answer = activity.execute(granted)
        token = answer.fetch("approval_token")
        expect(answer).to include("approved" => true, "recorded" => true)
        digest = Fleet::Registry::ApprovalTokens.args_digest({ "replicas" => 2 }, [])
        consumed = store.approval_tokens.consume(token: token, run_id: "run_1", call_id: "c", tool: "scale",
                                                 args_digest: digest, key: "k", now: clock.call.iso8601)
        expect(consumed&.status).to eq("fresh")
        issued = store.audit_for_run("run_1").find { |e| e.kind == "approval.token_issued" }
        expect(issued&.detail).to eq("request_id" => "apr_1")
        expect(store.audit_for_run("run_1").map { |e| e.detail.to_s }.join).not_to include(token)
      end

      it "hands a retried activity a fresh token in place of the unused one, and none once it was used" do
        first = activity.execute(granted).fetch("approval_token")
        second = activity.execute(granted).fetch("approval_token")
        expect(second).not_to eq(first)
        digest = Fleet::Registry::ApprovalTokens.args_digest({ "replicas" => 2 }, [])
        store.approval_tokens.consume(token: second, run_id: "run_1", call_id: "c", tool: "scale",
                                      args_digest: digest, key: "k", now: clock.call.iso8601)
        expect(activity.execute(granted)).not_to have_key("approval_token")
      end

      it "issues none for a denial, a timeout's decision, or a decision with no call" do
        undecided = decision.to_h.merge("approved_call" => approved_call)
        expect(activity.execute(undecided)).not_to have_key("approval_token")
        timed_out = described_class.new(store: Fleet::Registry::MemoryStore.new.tap do |s|
          s.record_approval(Fleet::Registry::ApprovalRecord.new(request: request, created_at: "c"))
        end, notifier: notifier, clock: clock)
        expect(timed_out.execute(granted.merge("approver" => "timeout"))).not_to have_key("approval_token")
        plain = described_class.new(store: Fleet::Registry::MemoryStore.new.tap do |s|
          s.record_approval(Fleet::Registry::ApprovalRecord.new(request: request, created_at: "c"))
        end, notifier: notifier, clock: clock)
        expect(plain.execute(granted.except("approved_call"))).not_to have_key("approval_token")
      end
    end

    it "is idempotent for the same decision and refuses a conflicting one" do
      activity.execute(decision.to_h)
      activity.execute(decision.to_h)
      expect(store.audit_for_run("run_1").size).to eq(1)
      conflicting = decision.to_h.merge("approved" => true)
      expect { activity.execute(conflicting) }.to raise_error(Temporalio::Error::ApplicationError) { |e|
        expect(e.type).to eq("AlreadyDecided")
        expect(e.non_retryable).to be(true)
      }
    end

    it "keeps the decision the gateway recorded on an OpenAPPA request when the workflow's own differs" do
      appa = Fleet::Contracts::ApprovalRequest.from_hash(request.to_h.merge("id" => "run_1:appa:x"))
      store.record_approval(Fleet::Registry::ApprovalRecord.new(request: appa, created_at: "c"))
      clicked = Fleet::Contracts::ApprovalDecision.new(request_id: "run_1:appa:x", approved: true, approver: "u1")
      store.decide_approval(clicked)
      timeout = { "request_id" => "run_1:appa:x", "approved" => false, "approver" => "timeout" }
      expect(activity.execute(timeout)).to eq("request_id" => "run_1:appa:x", "approved" => true, "recorded" => false)
      expect(activity.execute(clicked.to_h)).to include("recorded" => true)
      expect(store.find_approval("run_1:appa:x").decision.to_h).to eq(clicked.to_h)
      expect(store.audit_for_run("run_1")).to eq([])
    end

    it "refuses an unknown request without retry" do
      expect { activity.execute(decision.to_h.merge("request_id" => "nope")) }
        .to raise_error(Temporalio::Error::ApplicationError) { |e| expect(e.type).to eq("UnknownApproval") }
    end
  end

  describe Fleet::Control::CreateRunActivity do
    subject(:activity) { described_class.new(store: store, notifier: notifier, clock: clock) }

    it "creates the run once and audits run_started" do
      expect(activity_name(activity)).to eq("registry.create_run")
      record = Factories.run_record
      expect(activity.execute(record.to_h)).to eq("run_id" => "run_1", "created" => true)
      expect(activity.execute(record.to_h)).to eq("run_id" => "run_1", "created" => false)
      expect(store.get_run("run_1").to_h).to eq(record.to_h)
      expect(store.audit_for_run("run_1").map(&:kind)).to eq(["run_started"])
    end
  end

  describe Fleet::Control::FinishRunActivity do
    subject(:activity) { described_class.new(store: store, notifier: notifier, clock: clock) }

    it "settles spend from the ledger and closes the run" do
      expect(activity_name(activity)).to eq("registry.finish_run")
      store.create_run(Factories.run_record)
      store.reserve_quota(agent: Factories.agent_ref, run_id: "run_1", amount_usd_micros: 5_000_000,
                          daily_cap_micros: 10_000_000, monthly_cap_micros: nil, now: "2026-10-31T00:00:00Z")
      store.record_cost(Fleet::Registry::CostRecord.new(run_id: "run_1", turn: 1, agent: Factories.agent_ref,
                                                        root_run_id: "run_1", provider: "anthropic", model: "m",
                                                        usage: Fleet::Contracts::Usage.new, cost_usd_micros: 250_000,
                                                        created_at: "x"))
      outcome = Fleet::Contracts::RunOutcome.new(status: "succeeded", summary: "ok", turns: 4, tool_calls: 2)
      out = activity.execute("run_id" => "run_1", "outcome" => outcome.to_h)
      expect(out).to eq("run_id" => "run_1", "status" => "succeeded", "spend_usd_micros" => 250_000)
      run = store.get_run("run_1")
      expect(run.status).to eq("succeeded")
      expect(run.finished_at).to eq("2026-10-31T01:00:00Z")
      expect(run.spend_usd_micros).to eq(250_000)
      expect(run.turns).to eq(4)
      expect(run.outcome.spend_usd_micros).to eq(250_000)
      expect(store.audit_for_run("run_1").first.to_h).to include("kind" => "run_finished")
      expect(store.audit_for_run("run_1").first.detail).to include("quota_settled" => true)
      expect(store.quota_usage(agent: Factories.agent_ref, now: "2026-10-31T01:00:00Z").to_h)
        .to include("daily_usd_micros" => 250_000, "reserved_usd_micros" => 0)
    end
  end

  describe Fleet::Control::CostSettleActivity do
    subject(:activity) { described_class.new(store: store, notifier: notifier, clock: clock) }

    it "copies the ledger total onto the run" do
      expect(activity_name(activity)).to eq("cost.settle")
      store.create_run(Factories.run_record)
      expect(activity.execute("run_id" => "run_1")).to eq("run_id" => "run_1", "spend_usd_micros" => 0)
      expect(store.audit_for_run("run_1").first.kind).to eq("cost_settled")
    end
  end
end
