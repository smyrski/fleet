# typed: false
# frozen_string_literal: true

# IRSA end to end (design §10, "Platform identity"). The stack gives the brain a role ARN
# and a web identity token file instead of AWS keys (E2E::IRSA), with STS pointed at the
# fake STS. A Bedrock run must assume the role, sign every Converse request with the
# assumed credentials, and refresh them before they expire, mid-run included.
RSpec.describe "Bedrock through IRSA web identity", :e2e do
  let(:agent) { "e2e-cache-bedrock" }
  let(:sigv4) { %r{\AAWS4-HMAC-SHA256 Credential=(ASIAFAKE\d{12})/\d{8}/us-east-1/bedrock/aws4_request, } }

  before { deploy_agent(agent) }

  # One tool call, then the answer. `hold` keeps the first answer back until the spec opens
  # the gate, so the run can be paused between its two Converse requests.
  define_method(:script) do |hold: nil|
    first = { "match" => { "api" => "bedrock", "contains" => "Trigger source" }, "text" => "Echoing.",
              "tool_calls" => [{ "name" => "scripts__echo", "arguments" => { "text" => "irsa" } }] }
    first["hold"] = hold if hold
    { "name" => "irsa", "responses" => [
      first,
      { "match" => { "api" => "bedrock", "tool" => "scripts__echo", "tool_result" => "IRSA" },
        "text" => "Echo returned IRSA." }
    ] }
  end

  define_method(:start_run) do
    reply = gateway.start_run("e2e", agent, { "text" => "irsa" })
    expect(reply.status).to eq(202)
    reply.body.fetch("workflow_id")
  end

  # The access key id in each request's SigV4 Authorization header (the fake LLM keeps the
  # credential scope and redacts the signature).
  define_method(:signing_keys) do |requests|
    requests.map do |request|
      key = request.dig("headers", "authorization").to_s[sigv4, 1]
      expect(key).not_to be_nil, "not signed with fake STS credentials: #{request['headers'].inspect}"
      key
    end
  end

  define_method(:wall_ms) { Process.clock_gettime(Process::CLOCK_REALTIME, :millisecond) }

  it "assumes the role through STS and signs every Converse request with the assumed credentials" do
    fake_llm.load(script)
    outcome = wait_for_workflow(start_run)
    expect(outcome["status"]).to eq("succeeded"), outcome.inspect

    requests = fake_llm.requests
    expect(requests.pluck("api", "status")).to eq([["bedrock", 200], ["bedrock", 200]])
    expect(requests.map { |r| r.dig("headers", "x-amz-security-token") }).to all(eq("[redacted]"))
    signing_keys(requests).each do |key|
      issued = fake_sts.issued(key)
      expect(issued).to include("action" => "AssumeRoleWithWebIdentity", "role_arn" => E2E::IRSA::ROLE_ARN,
                                "status" => 200)
      expect(issued["role_session_name"]).to start_with("fleet-brain-")
    end
    expect(fake_sts.calls.pluck("status")).to all(eq(200))
  end

  it "refreshes the credentials mid-run before they expire" do
    fake_llm.load(script(hold: "irsa-refresh"))
    workflow_id = start_run
    first_key = signing_keys(fake_llm.wait_for_requests(1)).first
    first = fake_sts.issued(first_key)
    # Keep the run waiting on its first answer until those credentials have lapsed, so the
    # second request can only be signed if the brain refreshed in between.
    E2E.wait_until(timeout_ms: E2E::IRSA::DURATION_MS + 5_000, interval_ms: 100,
                   message: "credentials #{first_key} to expire") { wall_ms > first.fetch("expires_at_ms") }
    fake_llm.open_gate("irsa-refresh")
    outcome = wait_for_workflow(workflow_id)
    expect(outcome["status"]).to eq("succeeded"), outcome.inspect

    requests = fake_llm.requests
    expect(requests.size).to eq(2)
    second_key = signing_keys(requests).last
    expect(second_key).not_to eq(first_key)
    second = fake_sts.issued(second_key)
    expect(second).to include("role_arn" => E2E::IRSA::ROLE_ARN, "status" => 200)
    expect(second.fetch("issued_at_ms")).to be > first.fetch("issued_at_ms")
    expect(second.fetch("expires_at_ms")).to be > first.fetch("expires_at_ms")
  end
end
