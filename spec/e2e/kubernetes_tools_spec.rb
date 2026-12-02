# typed: false
# frozen_string_literal: true

require "fileutils"
require "json"
require "net/http"
require "securerandom"
require "vault"
require "yaml"

# The kubernetes tool service end to end (ADR-0011 §2, ADR-0012), with dev Vault
# (FLEET_E2E_VAULT=1). Dev Vault's kubernetes engine, pointed at the stack's fake Kubernetes
# API, issues the service account tokens of the e2e-kube agent's two credentials; the fake API
# opens only to tokens it issued, and serves the payments scenario (spec/support/fake_kubernetes.rb).
#
# - Turn 1 asks for kubernetes__rollout_undo. The run starts untrusted and the write needs
#   trusted data, so it waits for a person from that first turn, the trigger named as why.
#   Approved, it runs once with the approval-gated write credential, its approval token spent.
# - Turn 2 reads: pods (with the read credential), a Secret (keys only, never values), and a
#   ConfigMap through the allowlisted `request`; a `request` for Secrets is refused.
# - While the run is held, the spec drives the mount itself: a call into another namespace is
#   refused, the write without its approval token is refused, and `request` for Secrets is
#   refused again.
RSpec.describe "The kubernetes tool service end to end", :e2e do
  let(:suffix) { SecureRandom.hex(3) }
  let(:vault) { Vault::Client.new(address: stack.vault_url, token: "root") }
  let(:agent_name) { "e2e-kube-#{suffix}" }
  let(:gate) { "kube-#{suffix}" }
  let(:kube) { E2E::ToolServices.kube }

  before do
    skip "the kubernetes service leases with the run's tool token: run with FLEET_E2E_VAULT=1" unless stack.vault?
    kube.reset_api
    configure_kubernetes
  end

  it "reads with the read credential, gates the rollback from turn 1 and runs it once, and keeps to its limits" do
    record = deploy_agent(agent_dir)
    fake_llm.load(script)
    reply = gateway.start_run("e2e", agent_name, { "text" => "checkout is failing after the deploy" })
    expect(reply.status).to eq(202)
    run_id = reply.body.fetch("run_id")

    # The rollback waits for a person from turn 1, the trigger named as the untrusted input,
    # before anything reached the cluster.
    request = waiting_request(run_id)
    trigger = "trigger: api event #{run_row(run_id).trigger_id}"
    expect([request.call.name, request.tainted_by]).to eq(["kubernetes__rollout_undo", [trigger]])
    expect(request.credential).to eq("k8s-rw")
    expect(kube.api.writes).to be_empty
    approve(request)
    fake_llm.wait_for_requests(3) # held after the reads

    # The rollback ran once, with the write credential's token, and spent its approval token.
    writes = kube.api.writes
    expect(writes.map { |w| [w.verb, w.path, kube.account_of(w.authorization)] })
      .to eq([["PATCH", "/apis/apps/v1/namespaces/payments/deployments/checkout", "fleet-e2e-rollback"]])
    deployment = kube.api.find("deployments", "payments", "checkout")
    expect(deployment.dig("spec", "template", "spec", "containers", 0, "image"))
      .to eq("registry.internal/payments/checkout:v2.13.2")
    token_row = Registry::ApprovalToken.find_by(run_id: run_id)
    expect(token_row.attributes).to include("call_id" => "toolu_undo", "tool" => "rollout_undo")
    expect(token_row.consumed_at).not_to be_nil

    # The reads used the read credential, and no Secret value reached the transcript.
    reads = kube.api.requests.select { |r| r.verb == "GET" }
    expect(reads.map { |r| kube.account_of(r.authorization) }.uniq).to contain_exactly("fleet-e2e-reader",
                                                                                       "fleet-e2e-rollback")
    expect(reads.select { |r| r.path.end_with?("/pods") }.map { |r| kube.account_of(r.authorization) })
      .to eq(["fleet-e2e-reader"])
    results = tool_results(run_id)
    expect(results[0]).to include("rolled back to revision 2")
    expect(results[1]).to include("checkout-7d9f8c6b5-x2k4q", "CrashLoopBackOff")
    expect(results[2]).to include("password: \"[redacted: 28 bytes]\"")
    expect(results[3]).to include("kubernetes.request: get on secrets is not in this agent's allowlist")
    expect(results[4]).to include("LOG_LEVEL: info")
    texts = transcript(run_id).map(&:content).join + audit_events(run_id).map { |e| e.detail.to_s }.join
    expect(texts).not_to include("c3VwZXItc2VjcmV0", "super-secret")

    # The mount itself, as the sandbox calls it.
    bearer = mount_bearer(run_id, record.plan)
    elsewhere = mount_call(bearer, "get", { "kind" => "pods", "namespace" => "ledger" })
    expect(elsewhere).to eq([true, 'kubernetes.get: namespace is pinned to "payments" for this agent'])
    replayed = mount_call(bearer, "rollout_undo", { "name" => "checkout", "namespace" => "payments" },
                          call: { "X-Fleet-Tool-Call" => "toolu_undo", "X-Fleet-Approval-Token" => "not-the-token",
                                  "X-Fleet-Idempotency-Key" => "replay-1" })
    expect(replayed.first).to be(true)
    expect(replayed.last).to include("not valid for this call")
    secrets = mount_call(bearer, "request", { "verb" => "get", "resource" => "secrets", "name" => "checkout-db",
                                              "namespace" => "payments", "allow" => { "configmaps" => ["get"] } })
    expect(secrets.last).to include("get on secrets is not in this agent's allowlist")
    expect(kube.api.writes.size).to eq(1)

    fake_llm.open_gate(gate)
    expect(wait_for_workflow(reply.body.fetch("workflow_id"))["status"]).to eq("succeeded")
  end

  # ---- helpers

  define_method(:waiting_request) do |run_id|
    E2E.wait_until(timeout_ms: 90_000, message: "run #{run_id} waiting for approval") do
      run_row(run_id)&.status == "waiting_approval"
    end
    store.find_approval(Registry::Approval.where(run_id: run_id).sole.request_id).request
  end

  define_method(:approve) do |request|
    reply = gateway.signal(request.run_id, "approval", { "request_id" => request.id, "approved" => true,
                                                         "approver" => "e2e-oncall" })
    expect(reply.status).to be < 300
  end

  define_method(:tool_results) do |run_id|
    transcript(run_id).select { |m| m.role == "tool" }.map(&:content)
  end

  define_method(:mount_bearer) do |run_id, plan|
    bearer, digest = Fleet::Registry::MountTokens.mint
    store.mount_tokens.issue(Fleet::Registry::MountTokenRecord.new(digest: digest, run_id: run_id, plan: plan,
                                                                   created_at: Time.now.utc.iso8601))
    bearer
  end

  # One tools/call through the kubernetes mount, with the sandbox's X-Fleet-* headers in
  # `call`; [isError, text].
  define_method(:mount_call) do |bearer, tool, args, call: {}|
    uri = URI("#{stack.gateway_url}/mcp/kubernetes")
    headers = { "Content-Type" => "application/json", "Accept" => "application/json, text/event-stream",
                "Authorization" => "Bearer #{bearer}", "X-Fleet-Tool-Call" => "toolu_spec",
                "X-Fleet-Idempotency-Key" => "spec-key" }.merge(call)
    request = Net::HTTP::Post.new(uri, headers)
    request.body = JSON.generate(jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: tool, arguments: args })
    result = JSON.parse(Net::HTTP.start(uri.host, uri.port) { |http| http.request(request) }.body).fetch("result")
    [result["isError"] == true, result.dig("content", 0, "text").to_s]
  end

  define_method(:agent_dir) do
    dir = File.join(stack.work_dir, "kube", agent_name)
    FileUtils.rm_rf(dir)
    FileUtils.mkdir_p(File.dirname(dir))
    FileUtils.cp_r(File.expand_path("fixtures/tool_services/agents/e2e-kube", __dir__), dir)
    path = File.join(dir, "agent.yaml")
    agent = YAML.safe_load_file(path)
    agent["metadata"]["name"] = agent_name
    File.write(path, YAML.dump(agent))
    dir
  end

  # Dev Vault's kubernetes engine against the fake API: one role per credential, each bound to
  # its own existing service account in payments.
  define_method(:configure_kubernetes) do
    begin
      vault.sys.mount("kubernetes", "kubernetes")
    rescue Vault::HTTPClientError => e
      raise unless e.message.include?("path is already in use")
    end
    vault.logical.write("kubernetes/config", kubernetes_host: E2E::ToolServices.kube_url_for_vault,
                                             service_account_jwt: "e2e-not-a-jwt", disable_local_ca_jwt: true)
    { "e2e-kube-ro" => "fleet-e2e-reader", "e2e-kube-rw" => "fleet-e2e-rollback" }.each do |role, account|
      vault.logical.write("kubernetes/roles/#{role}", allowed_kubernetes_namespaces: ["payments"],
                                                      service_account_name: account,
                                                      token_default_ttl: "10m", token_max_ttl: "20m")
    end
  end

  define_method(:script) do
    { "name" => "kubernetes-tools",
      "responses" => [
        { "match" => { "contains" => "Trigger source" }, "text" => "Rolling back first.",
          "tool_calls" => [{ "id" => "toolu_undo", "name" => "kubernetes__rollout_undo",
                             "arguments" => { "name" => "checkout" } }] },
        { "match" => { "tool" => "kubernetes__rollout_undo" }, "text" => "Checking the cluster.",
          "tool_calls" => [
            { "name" => "kubernetes__get", "arguments" => { "kind" => "pods", "label_selector" => "app=checkout" } },
            { "name" => "kubernetes__get", "arguments" => { "kind" => "secrets", "name" => "checkout-db" } },
            { "name" => "kubernetes__request",
              "arguments" => { "verb" => "get", "resource" => "secrets", "name" => "checkout-db" } },
            { "name" => "kubernetes__request",
              "arguments" => { "verb" => "get", "resource" => "configmaps", "name" => "checkout-config" } }
          ] },
        { "match" => { "tool" => "kubernetes__request" }, "hold" => gate, "text" => "Rolled back and checked." }
      ] }
  end
end
