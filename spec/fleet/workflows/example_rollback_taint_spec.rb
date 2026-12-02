# typed: false
# frozen_string_literal: true

require "fleet/call_credentials"
require "fleet/controller"
require "fleet/workflows"
require "support/agent_fixture"
require_relative "../../support/loop_helpers"

# The Phase 3 exit scenario on the real example (design §16, §19): examples/k8s-alert-triage
# reads the checkout logs and the pod's events, then rolls back with
# `kubernetes__rollout_undo`. The rollback is a write (approval by default) whose contract
# needs trusted data, so it always waits for a person and runs with the gated write binding
# k8s-payments-rollback; the approval says which untrusted inputs the run acted on: its
# trigger (every run starts untrusted, ADR-0012), then the reads. The shell holds no
# credentials and reaches no service (ADR-0011), so the suspicious run still does text work
# in it without a person.
RSpec.describe "examples/k8s-alert-triage rollback after reading logs" do # rubocop:disable RSpec/DescribeClass
  include LoopHelpers

  let(:dir) { File.expand_path("../../../examples/k8s-alert-triage", __dir__) }
  let(:plan) do
    catalog = Fleet::Controller::Catalog.load(Fleet::Controller::Catalog.detect_root(dir))
    manifest = Fleet::Schema::AgentManifest.load(dir)
    Fleet::Controller::Resolver.resolve(manifest, catalog, introspector: AgentFixture::FakeIntrospector.new)
  end
  let(:loop) { Fleet::Workflows::AgentLoop.new(Factories.run_input(plan: plan), clock: -> { 1_000.0 }) }
  let(:rollback) { tc("u", "kubernetes__rollout_undo", { "name" => "checkout" }) }
  let(:query) { 'turn 1: loki__query {"query":"{app=\"checkout\"} |= \"panic\""}' }

  before { boot(loop) }

  define_method(:read_logs_and_events) do
    turn(loop, [tc("q", "loki__query", { "query" => '{app="checkout"} |= "panic"' }),
                tc("e", "kubernetes__events", { "kind" => "Pod", "name" => "checkout-7d9f8c6b5-x2k4q" })])
    loop.tool_completed(tool_out(content: "panic: assignment to entry in nil map"))
    loop.tool_completed(tool_out(content: "2m  Warning  BackOff  pod/checkout-7d9f8c6b5-x2k4q  31  Back-off"))
    flush(loop)
  end

  it "resolves the taint policy from the example's contracts: logs, cluster reads and shell output lower trust" do
    expect(plan.taint.lowers).to include("loki__query" => "suspicious", "shell" => "suspicious",
                                         "kubernetes__get" => "suspicious", "kubernetes__describe" => "suspicious",
                                         "kubernetes__events" => "suspicious", "kubernetes__pod_status" => "suspicious",
                                         "kubernetes__rollout_status" => "suspicious")
    expect(plan.taint.requires).to eq("kubernetes__rollout_undo" => "trusted")
    expect(plan.flow_policy.enforcement).to eq("observe")
  end

  it "binds the cluster reads to k8s-payments-ro and only rollout_undo to the gated k8s-payments-rollback" do
    kubernetes = plan.mcp_servers.find { |s| s.name == "kubernetes" }
    expect([kubernetes.credentials, kubernetes.write_credentials])
      .to eq([["k8s-payments-ro"], ["k8s-payments-rollback"]])
    expect(Fleet::CallCredentials.for_call(plan, rollback)).to eq(["k8s-payments-rollback"])
    expect(Fleet::CallCredentials.for_call(plan, tc("g", "kubernetes__get", { "kind" => "pods" })))
      .to eq(["k8s-payments-ro"])
  end

  it "names the log query and the events in the rollback's approval, which runs with the gated credential" do
    read_logs_and_events
    turn(loop, [rollback])
    request = loop.next_step.input.request
    expect(request.credential).to eq("k8s-payments-rollback")
    expect(request.tainted_by).to eq(["trigger: api event evt_1", query,
                                      'turn 1: kubernetes__events {"kind":"Pod","name":"checkout-7d9f8c6b5-x2k4q"}'])
    expect(request.reason).to start_with("kubernetes__rollout_undo requires approval; taint: " \
                                         "kubernetes__rollout_undo needs trusted data, and the run's trust is " \
                                         "suspicious since it read untrusted input (trigger: api event evt_1; " \
                                         "#{query}; turn 1: kubernetes__events")
    loop.approval_requested
    loop.approval_decided(Fleet::Contracts::ApprovalDecision.new(request_id: request.id, approved: true,
                                                                 approver: "@payments-oncall"))
    loop.audited
    invoke = loop.next_step.input
    expect(invoke).to be_a(Fleet::Contracts::ToolInvokeInput)
    expect([invoke.call.name, invoke.call.arguments["name"], invoke.approved])
      .to eq(["kubernetes__rollout_undo", "checkout", true])
  end

  it "names the trigger in the rollback's approval when the run read nothing else" do
    expect([loop.state.trust, loop.state.tainted_by]).to eq(["suspicious", ["trigger: api event evt_1"]])
    turn(loop, [rollback])
    request = loop.next_step.input.request
    expect([request.credential, request.tainted_by]).to eq(["k8s-payments-rollback", ["trigger: api event evt_1"]])
    expect(request.reason).to include("taint: kubernetes__rollout_undo needs trusted data, and the run's trust is " \
                                      "suspicious since it read untrusted input (trigger: api event evt_1)")
  end

  it "runs the shell's text work after the log read without asking anyone, though the run is untrusted" do
    turn(loop, [tc("q", "loki__query", { "query" => '{app="checkout"} |= "panic"' })])
    loop.tool_completed(tool_out(content: "panic: assignment to entry in nil map"))
    flush(loop)
    turn(loop, [tc("g", "shell", { "command" => "grep -c panic /dev/null" })])
    invoke = loop.next_step.input
    expect(invoke).to be_a(Fleet::Contracts::ToolInvokeInput)
    expect([invoke.call.name, invoke.approved]).to eq(["shell", false])
  end
end
