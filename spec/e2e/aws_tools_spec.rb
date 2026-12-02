# typed: false
# frozen_string_literal: true

require "fileutils"
require "json"
require "net/http"
require "securerandom"
require "vault"
require "yaml"

# The aws tool service end to end (ADR-0011 §2, ADR-0012), with dev Vault
# (FLEET_E2E_VAULT=1). Dev Vault's AWS secrets engine, pointed at the stack's fake STS, issues
# the e2e-aws agent's two credentials as STS AssumeRole sessions (one role each); the fake AWS
# (spec/e2e/support/fake_aws.rb) opens only to keys the fake STS issued and records which key
# signed each call, in which region.
#
# - Turn 1 asks for aws__set_desired_capacity. The run starts untrusted and the write needs
#   trusted data, so it waits for a person from that first turn, the trigger named as why.
#   Approved, it runs once with the approval-gated write credential, its approval token spent.
# - Turn 2 reads with the read credential: CloudWatch metrics, the Auto Scaling group through
#   `describe`, and its scaling activities through the allowlisted `call`; a `call` the
#   allowlist does not name is refused.
# - While the run is held, the spec drives the mount itself: another region is refused, the
#   write with a token that is not its own is refused, and the unlisted `call` is refused again.
# - No leased key reaches the transcript or the audit log.
RSpec.describe "The aws tool service end to end", :e2e do
  let(:suffix) { SecureRandom.hex(3) }
  let(:vault) { Vault::Client.new(address: stack.vault_url, token: "root") }
  let(:agent_name) { "e2e-aws-#{suffix}" }
  let(:gate) { "aws-#{suffix}" }
  let(:aws) { E2E::ToolServices.aws }
  let(:sts) { E2E::IRSA.sts }
  let(:pins) { { "region" => "us-east-1", "account" => E2E::ToolServices::FakeAws::ACCOUNT } }

  before do
    skip "the aws service leases with the run's tool token: run with FLEET_E2E_VAULT=1" unless stack.vault?
    aws.reset
    configure_aws
  end

  it "reads with STS keys from Vault, gates the scaling from turn 1 and runs it once, and keeps to its pins" do
    record = deploy_agent(agent_dir)
    fake_llm.load(script)
    reply = gateway.start_run("e2e", agent_name, { "text" => "checkout is saturated" })
    expect(reply.status).to eq(202)
    run_id = reply.body.fetch("run_id")

    # The scaling waits for a person from turn 1, the trigger named as the untrusted input,
    # before anything reached AWS.
    request = waiting_request(run_id)
    trigger = "trigger: api event #{run_row(run_id).trigger_id}"
    expect([request.call.name, request.tainted_by]).to eq(["aws__set_desired_capacity", [trigger]])
    expect(request.credential).to eq("aws-rw")
    expect(aws.calls).to be_empty
    approve(request)
    fake_llm.wait_for_requests(3) # held after the reads
    results = tool_results(run_id)
    expect(results[0]).to eq("Auto Scaling group checkout desired capacity set from 2 to 4 (min 1, max 6)")

    # Vault assumed one role per credential at the fake STS.
    assumed = sts.calls.select { |c| c["action"] == "AssumeRole" && c["status"] == 200 }
    expect(assumed.pluck("role_arn").uniq)
      .to contain_exactly("arn:aws:iam::111122223333:role/e2e-aws-ro", "arn:aws:iam::111122223333:role/e2e-aws-rw")
    role = ->(call) { sts.role_of(call.access_key_id).to_s.split("/").last }

    # The scaling ran once, signed by the write credential, and spent its approval token.
    writes = aws.calls.select { |c| c.operation == "SetDesiredCapacity" }
    expect(writes.map { |c| [role.call(c), c.region, c.params["AutoScalingGroupName"], c.params["DesiredCapacity"]] })
      .to eq([%w[e2e-aws-rw us-east-1 checkout 4]])
    expect(aws.desired).to eq(4)
    token_row = Registry::ApprovalToken.find_by(run_id: run_id)
    expect(token_row.attributes).to include("call_id" => "toolu_scale", "tool" => "set_desired_capacity")
    expect(token_row.consumed_at).not_to be_nil

    # The reads used the read credential, all in the pinned region.
    reads = aws.calls.reject { |c| c.operation == "SetDesiredCapacity" }
    expect(reads.select { |c| %w[GetMetricData DescribeScalingActivities].include?(c.operation) }.map(&role).uniq)
      .to eq(["e2e-aws-ro"])
    expect(aws.calls.map(&:region).uniq).to eq(["us-east-1"])
    expect(results[1]).to include("CPUUtilization: 2 points", "2026-11-13T11:58:00Z  41.5", "87.25")
    expect(results[2]).to match(%r{checkout\s+1\s+4\s+6\s+1/1\s+ELB})
    expect(results[3]).to include("e2e scaling activity")
    expect(results[4]).to include("aws.call: ec2.TerminateInstances is not in this agent's allowlist")

    # The mount itself, as the sandbox calls it.
    bearer = mount_bearer(run_id, record.plan)
    elsewhere = mount_call(bearer, "cloudwatch_metrics",
                           pins.merge("namespace" => "AWS/EC2", "metric_name" => "CPUUtilization",
                                      "region" => "eu-west-1"))
    expect(elsewhere).to eq([true, 'aws.cloudwatch_metrics: region is pinned to "us-east-1" for this agent'])
    replayed = mount_call(bearer, "set_desired_capacity", pins.merge("name" => "checkout", "desired_capacity" => 4),
                          call: { "X-Fleet-Tool-Call" => "toolu_scale", "X-Fleet-Approval-Token" => "not-the-token",
                                  "X-Fleet-Idempotency-Key" => "replay-1" })
    expect(replayed.first).to be(true)
    expect(replayed.last).to include("not valid for this call")
    unlisted = mount_call(bearer, "call", pins.merge("service" => "ec2", "operation" => "TerminateInstances",
                                                     "allow" => { "autoscaling" => ["DescribeScalingActivities"] }))
    expect(unlisted.last).to include("ec2.TerminateInstances is not in this agent's allowlist")
    expect(aws.calls.count { |c| c.operation == "SetDesiredCapacity" }).to eq(1)

    # No leased key reached the transcript or the audit log.
    texts = transcript(run_id).map(&:content).join + audit_events(run_id).map { |e| e.detail.to_s }.join
    expect(texts).not_to include("fake-session-", *assumed.pluck("access_key_id"))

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

  # One tools/call through the aws mount, with the sandbox's X-Fleet-* headers in `call`;
  # [isError, text].
  define_method(:mount_call) do |bearer, tool, args, call: {}|
    uri = URI("#{stack.gateway_url}/mcp/aws")
    headers = { "Content-Type" => "application/json", "Accept" => "application/json, text/event-stream",
                "Authorization" => "Bearer #{bearer}", "X-Fleet-Tool-Call" => "toolu_spec",
                "X-Fleet-Idempotency-Key" => "spec-key" }.merge(call)
    request = Net::HTTP::Post.new(uri, headers)
    request.body = JSON.generate(jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: tool, arguments: args })
    result = JSON.parse(Net::HTTP.start(uri.host, uri.port) { |http| http.request(request) }.body).fetch("result")
    [result["isError"] == true, result.dig("content", 0, "text").to_s]
  end

  define_method(:agent_dir) do
    dir = File.join(stack.work_dir, "aws", agent_name)
    FileUtils.rm_rf(dir)
    FileUtils.mkdir_p(File.dirname(dir))
    FileUtils.cp_r(File.expand_path("fixtures/tool_services/agents/e2e-aws", __dir__), dir)
    path = File.join(dir, "agent.yaml")
    agent = YAML.safe_load_file(path)
    agent["metadata"]["name"] = agent_name
    File.write(path, YAML.dump(agent))
    dir
  end

  # Dev Vault's AWS engine with root keys the fake STS takes as they are, assuming one role
  # per credential at the fake STS (reached from Vault's container on the host).
  define_method(:configure_aws) do
    begin
      vault.sys.mount("aws", "aws")
    rescue Vault::HTTPClientError => e
      raise unless e.message.include?("path is already in use")
    end
    # Vault checks its root keys with GetCallerIdentity before it assumes a role.
    sts.add_user("AKIAFAKEVAULTROOT", "arn:aws:iam::111122223333:user/vault-e2e")
    sts_url = "http://host.containers.internal:#{stack.fake_sts_port}"
    vault.logical.write("aws/config/root", access_key: "AKIAFAKEVAULTROOT", secret_key: "e2e-vault-root-secret",
                                           region: "us-east-1", sts_region: "us-east-1", sts_endpoint: sts_url,
                                           iam_endpoint: sts_url)
    %w[e2e-aws-ro e2e-aws-rw].each do |name|
      vault.logical.write("aws/roles/#{name}", credential_type: "assumed_role",
                                               role_arns: ["arn:aws:iam::111122223333:role/#{name}"],
                                               default_sts_ttl: 900, max_sts_ttl: 3600)
    end
  end

  define_method(:script) do
    { "name" => "aws-tools",
      "responses" => [
        { "match" => { "contains" => "Trigger source" }, "text" => "Scaling out first.",
          "tool_calls" => [{ "id" => "toolu_scale", "name" => "aws__set_desired_capacity",
                             "arguments" => { "name" => "checkout", "desired_capacity" => 4 } }] },
        { "match" => { "tool" => "aws__set_desired_capacity" }, "text" => "Checking the group.",
          "tool_calls" => [
            { "name" => "aws__cloudwatch_metrics",
              "arguments" => { "namespace" => "AWS/EC2", "metric_name" => "CPUUtilization",
                               "dimensions" => { "AutoScalingGroupName" => "checkout" } } },
            { "name" => "aws__describe", "arguments" => { "kind" => "autoscaling_groups", "ids" => ["checkout"] } },
            { "name" => "aws__call",
              "arguments" => { "service" => "autoscaling", "operation" => "DescribeScalingActivities",
                               "params" => { "AutoScalingGroupName" => "checkout" } } },
            { "name" => "aws__call",
              "arguments" => { "service" => "ec2", "operation" => "TerminateInstances",
                               "params" => { "InstanceIds" => ["i-0a1"] } } }
          ] },
        { "match" => { "tool" => "aws__call" }, "hold" => gate, "text" => "Scaled and checked." }
      ] }
  end
end
