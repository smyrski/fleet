# typed: false
# frozen_string_literal: true

require "open3"
require "tmpdir"

# The OpenAPPA side of approvals end to end (design §9.6, §14): POST /appa/authority on the
# real gateway answering from Postgres, approval signals recording decisions, and
# `fleet validate` running the appa checks. The spec sends the consult the v0.38.1 runtime
# sends (appa-runtime/src/consult.rs, confirmed against the real runtime) with the run's
# own token, as the sandbox's authority relay forwards it; spec/e2e/appa_runtime_spec.rb
# drives the same endpoint from the real runtime. The gateway answers at once: a ruling,
# or 409 (no answer upstream) while a person has yet to decide; nothing is held open.
RSpec.describe "OpenAPPA authority end to end", :e2e do
  # How quickly an undecided consult must come back: no request waits on a person.
  define_method(:prompt_ms) { 3000 }

  define_method(:elapsed_ms) do |&blk|
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond)
    result = blk.call
    [result, Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond) - started]
  end

  define_method(:run_auth) do |run_id, secret: E2E::Stack::WEBHOOK_SECRETS.fetch("appa")|
    { "Authorization" => "Bearer #{Fleet::AppaIdentity.run_token(secret, run_id)}" }
  end

  define_method(:authority) do |run_id, arguments, headers: run_auth(run_id)|
    gateway.post("/appa/authority",
                 { "version" => 1, "kind" => "authority", "name" => "fleet-approval",
                   "declaration" => { "hint" => "Ask the agent's approvers to confirm this exact action.",
                                      "permits" => { "trust_below" => "trusted", "effects_containing" => [],
                                                     "attention" => ["*"] } },
                   "artifact" => { "tool" => "host/kagent/shell", "arguments" => arguments,
                                   "requirements" => [{ "kind" => "trust", "required" => "trusted" }] } },
                 headers: headers)
  end

  define_method(:approval_rows) do |run_id|
    Registry::Approval.where(run_id: run_id).order(:created_at).to_a
  end

  describe "when the runtime asks before any approval exists" do
    before { deploy_agent("e2e-echo") }

    # A real, finished run: the authority only needs the run row to exist.
    let(:run_id) do
      fake_llm.load("echo_then_answer")
      reply = gateway.start_run("e2e", "e2e-echo", { "text" => "appa" }, dedupe_key: "appa-#{SecureRandom.hex(4)}")
      wait_for_workflow(reply.body.fetch("workflow_id"))
      reply.body.fetch("run_id")
    end

    it "opens a request and answers pending at once, then approves once a signal decides it" do
      request_id = "#{run_id}:appa:#{Fleet::Gateway::Authority.call_id('shell', { 'command' => 'ls' })}"
      pending, took = elapsed_ms { authority(run_id, { "command" => "ls" }) }
      expect(pending.status).to eq(409)
      expect(pending.body).to eq("error" => "approval #{request_id} awaits a decision", "request_id" => request_id)
      expect(pending.headers["x-fleet-approval-request"]).to eq(request_id)
      expect(took).to be < prompt_ms
      again = authority(run_id, { "command" => "ls" }) # a repeated consult finds the same request
      expect([again.status, again.headers["x-fleet-approval-request"]]).to eq([409, request_id])

      rows = approval_rows(run_id)
      expect(rows.map(&:request_id)).to eq([request_id])
      expect(rows.first.decision).to be_nil
      requested = audit_events(run_id).find { |e| e.kind == "approval.requested" }
      expect(requested.detail).to include("request_id" => request_id, "source" => "appa")

      signal = gateway.signal(run_id, "approval", { "request_id" => request_id, "approved" => true,
                                                    "approver" => "e2e-oncall", "note" => "looks fine" })
      expect(signal.status).to eq(202)
      expect(signal.body).to include("recorded" => true, "approved" => true)
      expect(JSON.parse(approval_rows(run_id).first.decision)).to include("approved" => true,
                                                                          "approver" => "e2e-oncall")
      decided = audit_events(run_id).find { |e| e.kind == "approval.decided" }
      expect([decided.actor, decided.detail["source"]]).to eq(%w[e2e-oncall appa])

      approved = authority(run_id, { "command" => "ls" })
      expect(approved.body["answer"]).to eq("ruling" => "approve", "reason" => "approved by e2e-oncall: looks fine")
      expect(approved.headers["x-fleet-approval-request"]).to eq(request_id)
      expect(approval_rows(run_id).size).to eq(1)
    end

    it "rejects callers without a run token signed with the appa secret, and runs it does not know" do
      api = { "Authorization" => "Bearer #{E2E::Stack::WEBHOOK_SECRETS.fetch('api')}" }
      expect(authority(run_id, {}, headers: api).status).to eq(401)
      expect(authority(run_id, {}, headers: run_auth(run_id, secret: "wrong")).status).to eq(401)
      expect(authority("run_does_not_exist", {}).status).to eq(404)
    end
  end

  describe "when the workflow already raised the approval" do
    before { deploy_agent("e2e-approval") }

    it "answers from the workflow's request, matched by tool and arguments, without opening another" do
      fake_llm.load("appa_authority")
      reply = gateway.start_run("e2e", "e2e-approval", { "text" => "approve me" },
                                dedupe_key: "appa-#{SecureRandom.hex(4)}")
      run_id = reply.body.fetch("run_id")
      rows = E2E.wait_until(timeout_ms: 60_000, message: "the workflow's approval row") do
        found = approval_rows(run_id)
        found unless found.empty?
      end
      request_id = rows.first.request_id
      expect(request_id).to match(/\A#{Regexp.escape(run_id)}:\d+:toolu_appa_shell\z/)

      pending, took = elapsed_ms { authority(run_id, { "command" => "echo approved" }) }
      expect([pending.status, pending.body["request_id"]]).to eq([409, request_id])
      expect(pending.headers["x-fleet-approval-request"]).to eq(request_id)
      expect(took).to be < prompt_ms

      gateway.signal(run_id, "approval", { "request_id" => request_id, "approved" => true,
                                           "approver" => "e2e-oncall" })
      outcome = wait_for_workflow(reply.body.fetch("workflow_id"))
      expect(outcome["status"]).to eq("succeeded")

      approved = authority(run_id, { "command" => "echo approved" })
      expect(approved.body["answer"]).to eq("ruling" => "approve", "reason" => "approved by e2e-oncall")
      expect(approved.headers["x-fleet-approval-request"]).to eq(request_id)
      expect(approval_rows(run_id).map(&:request_id)).to eq([request_id])
      expect(audit_events(run_id).map { |e| e.detail["source"] }).not_to include("appa")
    end
  end

  describe "fleet validate" do
    let(:root) { File.expand_path("../..", __dir__) }
    let(:stub) { File.join(root, "spec", "support", "bin", "appa") }

    define_method(:validate) do |env|
      Open3.capture2e(env.merge("FLEET_REQUIRE_APPA" => "1"), File.join(root, "bin", "fleet"), "validate",
                      File.join(root, "examples", "k8s-alert-triage"), chdir: root)
    end

    it "runs appa describe --check and appa replay when appa is required (stub CLI)" do
      Dir.mktmpdir("fleet-e2e-appa") do |dir|
        log = File.join(dir, "appa.log")
        out, status = validate("FLEET_APPA_BIN" => stub, "APPA_STUB_LOG" => log)
        expect(status.success?).to be(true), out
        calls = File.readlines(log, chomp: true)
        expect(calls.map { |c| c.split.first }).to eq(%w[describe replay])
        expect(calls.first).to end_with("--adapter kagent --check")
        expect(calls.last).to end_with("examples/k8s-alert-triage/tests/policy")
      end
    end

    it "fails when appa is required but missing, or when replay fails" do
      out, status = validate("FLEET_APPA_BIN" => "/nonexistent/appa")
      expect(status.success?).to be(false)
      expect(out).to include("error    appa.toml: /nonexistent/appa not found")

      out, status = validate("FLEET_APPA_BIN" => stub, "APPA_STUB_FAIL" => "replay")
      expect(status.success?).to be(false)
      expect(out).to include("error    tests/policy: appa replay failed:")
      expect(out).to include("basic.appa:1: stub: got allow, want deny")
    end
  end
end
