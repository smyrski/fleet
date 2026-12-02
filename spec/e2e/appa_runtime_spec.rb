# typed: false
# frozen_string_literal: true

require "fileutils"
require "securerandom"
require "yaml"
require_relative "support/probe_mcp_server"

# The real OpenAPPA runtime end to end (design §9.6, ADR-0008). With FLEET_E2E_APPA=1 the
# stack runs the pinned v0.38.1 runtime image loaded with the e2e-appa agent's generated
# policy, and every local sandbox's hook client talks to it. The e2e-appa agent enforces;
# its one catalog server is a probe in this process (spec/e2e/fixtures/appa_runtime). Every
# session starts at the policy's starting label, suspicious (ADR-0012: a run's trigger is
# external content), so:
#
#   fetch   would lower the run's trust to suspicious, where it already is: nothing
#           narrows, so the runtime allows it at once (no accept or sanitizer offer)
#   deploy  needs trusted data: from the first turn it needs the fleet-approval authority,
#           whose approval names the trigger as the untrusted input
#   wipe    needs an effect no tool records: denied with no remedy
#
# The model (the fake LLM) picks offers by id with execute_remedy_plan; the sandbox runs
# them on the runtime's /mcp. The fleet-approval consult goes runtime -> the sandbox's
# relay (through the appa-loopback sidecar) -> POST /appa/authority, which opens an
# approval row in Postgres, posts it to the run's Slack thread and answers 409 at once (no
# answer upstream). The remedy call comes back to the workflow as awaiting that approval
# and the run waits durably (`waiting_approval`). An approver's click records the decision
# and signals the workflow, which executes the remedy again; that consult is answered from
# the decided row.
RSpec.describe "OpenAPPA runtime end to end", :e2e do
  let(:page) { "Release notes: deploy v2. key AKIAIOSFODNN7EXAMPLE token ghp_abcdefghijklmnopqrstuvwxyz0123456789" }
  let(:probes) do
    E2E::ProbeMcpServer.new(["appaprobe"],
                            tools: { "appaprobe" => { "fetch" => page, "deploy" => "deployed", "wipe" => "wiped" } })
                       .start
  end
  let(:approval_timeout) { nil } # overrides the agent's approvals.timeout

  before do
    skip "the real OpenAPPA runtime runs with FLEET_E2E_APPA=1" unless stack.appa?

    deploy_agent(agent_dir)
  end

  after { probes.stop }

  # The fixture repo under the stack's work dir with the catalog server pointed at this
  # example's probe.
  define_method(:agent_dir) do
    root = File.join(stack.work_dir, "appa-runtime", SecureRandom.hex(4))
    FileUtils.mkdir_p(File.dirname(root))
    FileUtils.cp_r(File.expand_path("fixtures/appa_runtime", __dir__), root)
    path = File.join(root, "tools", "appaprobe", "tool.yaml")
    tool = YAML.safe_load_file(path)
    tool["spec"]["url"] = probes.url_for("appaprobe")
    File.write(path, YAML.dump(tool))
    agent = File.join(root, "agents", "e2e-appa")
    if approval_timeout
      manifest = File.join(agent, "agent.yaml")
      doc = YAML.safe_load_file(manifest)
      doc["spec"]["approvals"]["timeout"] = approval_timeout
      File.write(manifest, YAML.dump(doc))
    end
    agent
  end

  # ---- the model's script

  define_method(:use) { |name, arguments = {}| { "name" => name, "arguments" => arguments } }
  define_method(:fetch) { use("appaprobe__fetch", { "url" => "https://notes" }) }
  define_method(:deploy) { |version| use("appaprobe__deploy", { "version" => version }) }
  # execute_remedy_plan with the n-th offer id the last denial quoted.
  define_method(:remedy) do |occurrence = 1|
    use("execute_remedy_plan",
        { "offer_id" => { "from_tool_result" => 'offer_id: "([0-9a-f]+)"', "occurrence" => occurrence } })
  end

  # One response: after `tool` answered with text containing `result` (or first, when
  # `tool` is nil), make `calls`, or end with `text`.
  define_method(:after_result) do |tool, result, calls: [], text: "", hold: nil|
    match = tool.nil? ? { "contains" => "Trigger source" } : { "tool" => tool, "tool_result" => result }
    { "match" => match, "tool_calls" => calls, "text" => text, "hold" => hold }.compact
  end

  define_method(:start) do |name, responses|
    fake_llm.load("name" => name, "responses" => responses)
    reply = gateway.start_run("e2e", "e2e-appa", { "text" => "release" }, dedupe_key: "appa-#{SecureRandom.hex(4)}")
    expect(reply.status).to eq(202)
    [reply.body.fetch("run_id"), reply.body.fetch("workflow_id")]
  end

  # Deploy v2 on the first turn, which needs fleet-approval: the model executes the
  # authority offer, and after the run's wait, `after` follows the remedy's second result.
  define_method(:authority_script) do |after|
    [after_result(nil, nil, calls: [deploy("v2")]),
     after_result("appaprobe__deploy", "Submit for approval", calls: [remedy(1)]),
     *after]
  end

  # The run's first untrusted input: its trigger (ADR-0012).
  define_method(:trigger_input) { |run_id| "trigger: api event #{run_row(run_id).trigger_id}" }

  define_method(:request_id_for) do |run_id|
    "#{run_id}:appa:#{Fleet::Gateway::Authority.call_id('appaprobe__deploy', { 'version' => 'v2' })}"
  end

  # The run waits durably: its row says so, and the remedy call already came back from the
  # sandbox (awaiting the approval), so nothing holds a sandbox call or a gateway request.
  define_method(:wait_for_approval_wait) do |run_id|
    E2E.wait_until(timeout_ms: 60_000, message: "run #{run_id} waiting for approval") do
      run_row(run_id).status == "waiting_approval"
    end
    awaiting = tool_rows(run_id).find { |r| r.call.name == "execute_remedy_plan" && r.status == "awaiting_approval" }
    expect(awaiting.approval_id).to eq(request_id_for(run_id))
    expect(Registry::Approval.find(request_id_for(run_id)).decision).to be_nil
  end

  # ---- what the run left behind

  define_method(:tool_rows) { |run_id| Registry::Queries.for(store).tool_calls_for_run(run_id) }
  define_method(:tool_results) { |run_id| transcript(run_id).select { |m| m.role == "tool" }.map(&:content) }
  define_method(:ran) { |tool| probes.requests.count { |r| r.rpc_method == "tools/call" && r.tool == tool } }
  # tool.turn_end activities the workflow completed (the runtime's /status is loopback-only).
  define_method(:turn_ends) do |workflow_id|
    events = temporal.workflow_handle(workflow_id).fetch_history.events
    scheduled = events.filter_map do |e|
      attrs = e.activity_task_scheduled_event_attributes
      e.event_id if attrs && attrs.activity_type.name == "tool.turn_end"
    end
    events.count do |e|
      done = e.activity_task_completed_event_attributes
      done && scheduled.include?(done.scheduled_event_id)
    end
  end

  it "allows a call the policy permits at once, and the tool runs" do
    run_id, workflow_id = start("appa-allow", [after_result(nil, nil, calls: [fetch]),
                                               after_result("appaprobe__fetch", "Release notes", text: "Read.")])
    expect(wait_for_workflow(workflow_id)["status"]).to eq("succeeded")
    # One proposal: the session started untrusted, so the fetch narrows nothing and needs no remedy.
    rows = tool_rows(run_id)
    expect(rows.map { |r| [r.call.name, r.status, r.result_status] }).to eq([%w[appaprobe__fetch finished ok]])
    expect(Registry::Approval.where(run_id: run_id)).to be_empty
    expect(ran("fetch")).to eq(1)
  end

  it "denies a call the policy refuses with no remedy, and the tool never runs" do
    run_id, workflow_id = start("appa-deny", [after_result(nil, nil, calls: [use("appaprobe__wipe")]),
                                              after_result("appaprobe__wipe", "No remedy is offered",
                                                           text: "The policy refused the wipe.")])
    expect(wait_for_workflow(workflow_id)["status"]).to eq("succeeded")
    row = tool_rows(run_id).find { |r| r.call.name == "appaprobe__wipe" }
    expect([row.status, row.decision.action, row.decision.source]).to eq(%w[denied deny appa])
    expect(row.decision.reason).to include("[appa] Blocked: appaprobe__wipe cannot run.",
                                           "requires a prior backup effect")
    expect(tool_results(run_id).first).to start_with("denied: [appa] Blocked")
    expect(ran("wipe")).to eq(0)
  end

  it "asks the fleet-approval authority through the relay and the gateway, waits durably, and runs the " \
     "re-proposed call once an approver clicks Approve in Slack" do
    steps = [
      after_result("execute_remedy_plan", "Call the appaprobe__deploy", calls: [deploy("v2")]),
      after_result("appaprobe__deploy", "deployed", text: "Deployed v2 after approval.")
    ]
    run_id, workflow_id = start("appa-authority", authority_script(steps))
    request_id = request_id_for(run_id)
    # The gateway posts the request to the run's thread (the output channel's) and answers
    # the consult at once; the run then waits for the decision.
    posted = fake_slack.wait_for("chat.postMessage") { |p| p["blocks"].is_a?(Array) && p["text"].include?(request_id) }
    wait_for_approval_wait(run_id)
    expect(ran("deploy")).to eq(0)
    expect(posted["params"]["channel"]).to eq("#e2e-appa")
    actions = posted["params"]["blocks"].find { |b| b["type"] == "actions" }["elements"].pluck("action_id")
    expect(actions).to eq(%W[approve:#{request_id} deny:#{request_id} details:#{request_id}])
    expect(Registry::Approval.where(run_id: run_id).pluck(:request_id)).to eq([request_id])
    message = posted.fetch("response").slice("channel", "ts")
    click = lambda do |user|
      gateway.slack_interaction({ "type" => "block_actions", "user" => { "id" => user },
                                  "container" => { "type" => "message", "channel_id" => message["channel"],
                                                   "message_ts" => message["ts"] },
                                  "actions" => [{ "action_id" => "approve:#{request_id}", "type" => "button" }] })
    end
    expect(click.call("U_RANDOM").status).to eq(200) # not an approver: told so, nothing recorded
    fake_slack.wait_for("chat.postEphemeral") { |p| p["user"] == "U_RANDOM" && p["text"].include?(request_id) }
    expect(store.find_approval(request_id).decision).to be_nil
    expect(click.call("U_APPROVER").status).to eq(200)
    expect(wait_for_workflow(workflow_id)["status"]).to eq("succeeded")

    record = store.find_approval(request_id)
    # Taint escalation (design §16): the runtime asked because the run started untrusted
    # (ADR-0012), and the request names its trigger, from the run's taint.start audit event.
    untrusted = trigger_input(run_id)
    expect(record.request.reason).to eq("OpenAPPA asks the fleet-approval authority: needs trusted data; " \
                                        "the run read untrusted input (#{untrusted})")
    expect(record.request.tainted_by).to eq([untrusted])
    escalated = posted["params"]["blocks"].filter_map { |b| b.dig("text", "text") }.grep(/\A\*Escalated/)
    expect(escalated).to eq(["*Escalated: the run read untrusted input before this call*\n• `#{untrusted}`"])
    expect([record.request.approvers, record.decision.approved, record.decision.approver])
      .to eq([["U_APPROVER"], true, "U_APPROVER"])
    events = audit_events(run_id).select { |e| e.kind.start_with?("approval.") }
    expect(events.map { |e| [e.kind, e.detail["request_id"], e.detail["source"]] })
      .to eq([["approval.requested", request_id, "appa"], ["approval.decided", request_id, "appa"]])
    expect(events.first.detail).to include("risk" => "write", "credential" => nil, "duplicate" => false,
                                           "sink" => "slack")
    clicked = audit_events(run_id).find { |e| e.kind == "slack.approval_decided" }
    expect([clicked.actor, clicked.detail["delivered"]]).to eq(["user:U_APPROVER", true])
    update = fake_slack.wait_for("chat.update") { |p| p["ts"] == message["ts"] }
    expect(update["params"]["text"]).to eq("Approved by U_APPROVER: appaprobe__deploy (#{request_id})")
    # Nothing else posted the request: the workflow raised none for the remedy call.
    expect(fake_slack.calls("chat.postMessage").count { |c| c["params"]["text"].include?(request_id) }).to eq(1)

    rows = tool_rows(run_id)
    expect(rows.map { |r| [r.call.name, r.status, r.decision&.source] }).to eq(
      [%w[appaprobe__deploy denied appa], %w[execute_remedy_plan finished yaml], %w[appaprobe__deploy finished yaml]]
    )
    expect(rows[0].turn).to eq(1)
    expect(rows[0].decision.reason).to include("trust is suspicious, below the required floor trusted")
    expect(rows[1].approval_id).to eq(request_id)
    # The model never saw the no-answer: after the wait it read the runtime's Authorized reply.
    expect(tool_results(run_id).grep(/\A\[appa\] Authorized/).size).to eq(1)
    expect(tool_results(run_id).join).not_to include("gave no answer")
    expect([ran("fetch"), ran("deploy")]).to eq([0, 1])
    statuses = audit_events(run_id).select { |e| e.kind == "approval_decided" }.map { |e| e.detail["approved"] }
    expect(statuses).to eq([true]) # the workflow's own record of the decision it waited for
    # One turn_end per Fleet turn that ran a sandbox call (three), each answered by the runtime.
    expect(turn_ends(workflow_id)).to eq(3)
  end

  it "tells the model why when an approver clicks Deny, and the call never runs" do
    steps = [after_result("execute_remedy_plan", "approval denied by U_APPROVER", text: "The deploy was denied.")]
    run_id, workflow_id = start("appa-authority-deny", authority_script(steps))
    request_id = request_id_for(run_id)
    posted = fake_slack.wait_for("chat.postMessage") { |p| p["blocks"].is_a?(Array) && p["text"].include?(request_id) }
    wait_for_approval_wait(run_id)
    message = posted.fetch("response").slice("channel", "ts")
    gateway.slack_interaction({ "type" => "block_actions", "user" => { "id" => "U_APPROVER" },
                                "container" => { "type" => "message", "channel_id" => message["channel"],
                                                 "message_ts" => message["ts"] },
                                "actions" => [{ "action_id" => "deny:#{request_id}", "type" => "button" }] })
    expect(wait_for_workflow(workflow_id)["status"]).to eq("succeeded")
    expect(tool_results(run_id).last).to eq("denied: approval denied by U_APPROVER")
    remedy_row = tool_rows(run_id).select { |r| r.call.name == "execute_remedy_plan" }.last
    expect([remedy_row.status, remedy_row.decision.source,
            remedy_row.approval_id]).to eq(["denied", "appa", request_id])
    expect(store.find_approval(request_id).decision.to_h).to include("approved" => false, "approver" => "U_APPROVER")
    expect(ran("deploy")).to eq(0)
  end

  context "when nobody decides in time" do
    let(:approval_timeout) { "4s" }

    it "applies the plan's timeout policy (deny), records it on the request, and tells the model" do
      steps = [after_result("execute_remedy_plan", "approval timed out after 4s", text: "Nobody approved the deploy.")]
      run_id, workflow_id = start("appa-authority-timeout", authority_script(steps))
      wait_for_approval_wait(run_id)
      expect(wait_for_workflow(workflow_id)["status"]).to eq("succeeded")
      expect(tool_results(run_id).last).to eq("denied: approval timed out after 4s")
      decision = store.find_approval(request_id_for(run_id)).decision
      expect([decision.approved, decision.approver, decision.note]).to eq([false, "timeout", "no decision within 4s"])
      expect(ran("deploy")).to eq(0)
    end
  end

  # Local mode: both sandboxes share the one runtime and the one relay port, and take turns
  # on it while each executes a remedy, so neither refuses to start.
  it "runs two authority waits at once in local mode, each relayed with its own run's token" do
    # Most specific first, every response reusable, so both runs follow the same script.
    steps = [
      after_result("execute_remedy_plan", "Call the appaprobe__deploy", calls: [deploy("v2")]),
      after_result("appaprobe__deploy", "deployed", text: "Deployed v2.")
    ]
    script = authority_script(steps).reverse.map { |r| r.merge("repeat" => true) }
    fake_llm.load("name" => "appa-concurrent", "responses" => script)
    runs = Array.new(2) do # run_id => workflow_id
      reply = gateway.start_run("e2e", "e2e-appa", { "text" => "release" }, dedupe_key: "appa-#{SecureRandom.hex(4)}")
      expect(reply.status).to eq(202)
      reply.body.values_at("run_id", "workflow_id")
    end.to_h
    # Both runs must be waiting at once before either is approved, so these stay two loops.
    runs.each_key { |run_id| wait_for_approval_wait(run_id) }
    runs.each_key do |run_id| # rubocop:disable Style/CombinableLoops
      reply = gateway.signal(run_id, "approval", { "request_id" => request_id_for(run_id), "approved" => true,
                                                   "approver" => "e2e-oncall" })
      expect(reply.body).to include("recorded" => true)
    end
    runs.each do |run_id, workflow_id|
      expect(wait_for_workflow(workflow_id)["status"]).to eq("succeeded")
      expect(Registry::Approval.where(run_id: run_id).pluck(:request_id)).to eq([request_id_for(run_id)])
      last = tool_rows(run_id).last
      expect([last.call.name, last.status]).to eq(%w[appaprobe__deploy finished])
    end
    expect(ran("deploy")).to eq(2)
  end

  # Subagents (design §12, ADR-0008 appendix "Subagents"): the parent's spawn_subagent is
  # a tool_call on the parent's runtime, whose contract needs no trust (every session starts
  # untrusted, ADR-0012); the child's answer comes back as that call's tool_result. The
  # child's own session starts untrusted too, so its deploy needs fleet-approval.
  context "with a subagent" do
    before { deploy_agent(File.join(File.dirname(agent_dir), "e2e-appa-child")) }

    define_method(:spawn) { use("spawn_subagent", { "agent" => "e2e-appa-child", "task" => "TASK-RT: deploy v3" }) }

    it "checks the spawn with the parent's runtime, binds the child to it, gates the child's deploy, and admits " \
       "the answer as its result" do
      child = lambda do |tool, result, calls|
        { "match" => { "contains" => "Task: TASK-RT", "tool" => tool, "tool_result" => result }.compact,
          "tool_calls" => calls }
      end
      child_steps = [
        child.call("appaprobe__deploy", "deployed",
                   [use("finish", { "status" => "succeeded", "summary" => "CHILD deployed v3" })]),
        child.call("execute_remedy_plan", "Call the appaprobe__deploy", [deploy("v3")]),
        child.call("appaprobe__deploy", "Submit for approval", [remedy(1)]),
        child.call(nil, nil, [deploy("v3")])
      ]
      run_id, workflow_id = start("appa-spawn", [after_result(nil, nil, calls: [spawn]), *child_steps,
                                                 after_result("spawn_subagent", "CHILD deployed v3",
                                                              text: "The child deployed v3.")])
      child_run = E2E.wait_until(timeout_ms: 60_000, message: "the child run") { store.child_runs(run_id).first }
      E2E.wait_until(timeout_ms: 60_000, message: "the child waiting for approval") do
        run_row(child_run.run_id).status == "waiting_approval"
      end
      request = store.find_approval(Registry::Approval.where(run_id: child_run.run_id).sole.request_id).request
      expect(request.tainted_by).to eq([trigger_input(run_id)]) # the parent's trigger, inherited
      expect(ran("deploy")).to eq(0)
      reply = gateway.signal(child_run.run_id, "approval", { "request_id" => request.id, "approved" => true,
                                                             "approver" => "U_APPROVER" })
      expect(reply.body).to include("recorded" => true)
      expect(wait_for_workflow(workflow_id)).to include("status" => "succeeded", "summary" => "The child deployed v3.")
      row = tool_rows(run_id).find { |r| r.call.name == "spawn_subagent" }
      expect([row.status, row.decision.action, row.decision.source]).to eq(%w[finished allow appa])
      child = store.child_runs(run_id).first
      expect([child.status, child.lineage.spawn_binding]).to eq(["succeeded", row.idempotency_key])
      # The child ran its deploy in its own runtime session once approved (an allowed call keeps
      # the YAML record).
      deployed = tool_rows(child.run_id).select { |r| r.call.name == "appaprobe__deploy" }
      expect(deployed.map { |r| [r.status, r.result_status] }).to eq([["denied", nil], %w[finished ok]])
      expect(ran("deploy")).to eq(1)
      expect(JSON.parse(tool_results(run_id).first)).to include("run_id" => child.run_id,
                                                                "summary" => "CHILD deployed v3")
    end
  end

  # Last: it stops and restarts the runtime.
  it "fails closed when the runtime cannot be reached" do
    run_id, workflow_id = start("appa-down", [after_result(nil, nil, calls: [deploy("v3")], hold: "appa-down"),
                                              after_result("appaprobe__deploy", "unreachable",
                                                           text: "Policy is down.")])
    fake_llm.wait_for_requests(1)
    begin
      stack.appa_stop!
      fake_llm.open_gate("appa-down")
      expect(wait_for_workflow(workflow_id)["status"]).to eq("succeeded")
    ensure
      stack.appa_start!
    end
    row = tool_rows(run_id).find { |r| r.call.name == "appaprobe__deploy" }
    expect([row.status, row.decision.source, row.decision.reason]).to eq(["denied", "appa", "appa runtime unreachable"])
    expect(ran("deploy")).to eq(0)
  end
end
