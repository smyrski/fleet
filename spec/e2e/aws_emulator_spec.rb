# typed: false
# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "net/http"
require "securerandom"
require "vault"
require "yaml"
require_relative "support/aws_emulator_seed"

# The aws tool service against a real AWS emulator (Floci, FLEET_E2E_AWS_EMULATOR=1) instead
# of the hand-written fake, with dev Vault (FLEET_E2E_VAULT=1). The spec seeds real resources
# in the emulator (support/aws_emulator_seed.rb), and dev Vault's AWS engine assumes the
# agent's two roles at the emulator's STS, so the whole lease path is the emulator's: the
# mount's GetCallerIdentity and every call are signed with those STS session keys.
#
# - Turn 1 asks for aws__set_desired_capacity, gated from that first turn; approved, it runs
#   once and the group in the emulator changes.
# - Turn 2 runs every read tool: cloudwatch_metrics over the seeded datapoints,
#   cloudwatch_alarms, cloudtrail_events, and `describe` for each kind, pinned to team=payments.
# - Turns 3 and 4 are approved writes through the generic `call`: EC2 RunInstances (nested
#   tag specifications; the server fills ClientToken from the run and the tool call) and ECS
#   RegisterTaskDefinition in snake_case (maps: docker labels, log options).
# - While the run is held, the spec drives `call` reads through the mount across services and
#   shapes: filters, timestamps, nested metric queries, snake_case, an ARN, a list of maps.
RSpec.describe "The aws tool service against an AWS emulator", :e2e do
  let(:suffix) { SecureRandom.hex(3) }
  let(:vault) { Vault::Client.new(address: stack.vault_url, token: "root") }
  let(:agent_name) { "e2e-awsemu-#{suffix}" }
  let(:gate) { "awsemu-#{suffix}" }
  let(:seed) { E2E::AwsEmulator::Seed.new(stack.aws_emulator_url, suffix: suffix) }
  let(:pins) { { "region" => "us-east-1", "account" => E2E::AwsEmulator::ACCOUNT } }
  let(:iso) { ->(time) { time.utc.iso8601 } }

  before do
    skip "needs the AWS emulator and dev Vault: run with FLEET_E2E_AWS_EMULATOR=1 FLEET_E2E_VAULT=1" unless
      stack.aws_emulator? && stack.vault?
    seed.all!
    configure_aws
  end

  it "leases at the emulator's STS, reads seeded resources, and runs approved writes the emulator keeps" do
    record = deploy_agent(agent_dir)
    fake_llm.load(script)
    reply = gateway.start_run("e2e", agent_name, { "text" => "checkout is saturated" })
    expect(reply.status).to eq(202)
    run_id = reply.body.fetch("run_id")

    # The scaling waits for a person from turn 1; nothing changed in the emulator yet.
    seen = []
    request = next_request(run_id, seen)
    expect([request.call.name, request.credential]).to eq(%w[aws__set_desired_capacity aws-rw])
    expect(group_state.first).to eq(2)
    approve(request)

    # Turn 3's RunInstances, then turn 4's RegisterTaskDefinition, each held for a person.
    launch = next_request(run_id, seen)
    expect([launch.call.name, launch.call.arguments["operation"]]).to eq(%w[aws__call RunInstances])
    approve(launch)
    register = next_request(run_id, seen)
    expect(register.call.arguments["operation"]).to eq("RegisterTaskDefinition")
    approve(register)
    fake_llm.wait_for_requests(5) # held after the writes
    results = tool_results(run_id)

    # Both credentials are STS sessions dev Vault assumed at the emulator.
    %w[e2e-awsemu-ro e2e-awsemu-rw].each do |role|
      expect(vault.logical.list("sys/leases/lookup/aws/creds/#{role}")).not_to be_empty
    end

    # set_desired_capacity ran once and the group changed in the emulator.
    expect(results[0]).to eq("Auto Scaling group #{seed.group} desired capacity set from 2 to 4 (min 1, max 6)")
    expect(group_state.first).to eq(4)
    token_row = Registry::ApprovalToken.find_by(run_id: run_id, call_id: "toolu_scale")
    expect(token_row.consumed_at).not_to be_nil

    # The reads, against what the spec seeded.
    first, second = seed.points
    expect(results[1]).to include("CPUUtilization: 2 points", "#{iso[first[0]]}  41.5", "#{iso[second[0]]}  87.25")
    expect(results[2]).to match(/ALARM\s+#{seed.alarm}\s+/)
    expect(results[2]).to include("AWS/EC2 CPUUtilization {AutoScalingGroupName=#{seed.group}} Average")
    expect(results[2]).to include(">= 80.0 for 2x300s", "e2e: CPU at 87.25")
    expect(results[3]).to eq("(none)") # Floci's LookupEvents records no management events
    expect(results[4]).to include(seed.web_instance, "web-#{suffix}")
    expect(results[4]).not_to include(seed.other_instance)
    expect(results[5]).to match(/#{seed.db}\s+available\s+db\.t3\.micro\s+postgres/)
    expect(results[6]).to match(/^web\s+ACTIVE\s+2/)
    expect(results[6]).to include("(1 not shown: outside this agent's resources)")
    expect(results[7]).to match(/#{seed.group}\s+1\s+4\s+6/)
    expect(results[8]).to include("target group #{seed.target_group_arn}")
    expect(results[8]).to match(/#{seed.web_instance}\s+8080/)

    # RunInstances: one instance, its tags mapped from the nested params, and the ClientToken
    # the server derived from the run and the tool call (so a retry carries the same one).
    expect(results[9]).to include("reservation_id:", "call-#{suffix}")
    launched = instances_named("call-#{suffix}")
    expect(launched.size).to eq(1)
    expect(launched.first.client_token).to eq(token_for(run_id, "toolu_launch", "ec2.RunInstances"))
    expect(launched.first.tags.to_h { |t| [t.key, t.value] }).to include("team" => "payments")
    expect(launched.first.metadata_options.http_tokens).to eq("required")

    # RegisterTaskDefinition: the maps arrived as maps.
    expect(results[10]).to include("task_definition_arn:", "web-#{suffix}")
    container = task_container("web-#{suffix}")
    expect(container.docker_labels).to eq("team" => "payments", "com.example.tier" => "web")
    expect(container.log_configuration.options).to eq("awslogs-group" => "/e2e/web", "awslogs-region" => "us-east-1")
    expect(container.port_mappings.map(&:container_port)).to eq([8080])

    # `call` reads through the mount, as the sandbox calls it.
    bearer = mount_bearer(run_id, record.plan)
    read = ->(service, operation, params) { mount_call(bearer, service, operation, params) }

    # A list of structures with nested lists (EC2 filters).
    error, text = read.call("ec2", "DescribeInstances",
                            "Filters" => [{ "Name" => "tag:Name", "Values" => ["call-#{suffix}"] }])
    expect(error).to be(false), text
    expect(text).to include(launched.first.instance_id, "client_token: #{launched.first.client_token}")

    # Timestamps as an ISO 8601 string and as Unix seconds, and lists of scalars (GetMetricStatistics).
    window = { "StartTime" => iso[seed.now - 3600], "EndTime" => iso[seed.now + 60] }
    error, text = read.call("cloudwatch", "GetMetricStatistics",
                            { "Namespace" => "AWS/EC2", "MetricName" => "CPUUtilization", "Period" => 60,
                              "Dimensions" => [{ "Name" => "AutoScalingGroupName", "Value" => seed.group }],
                              "Statistics" => %w[Average Maximum] }.merge(window, "EndTime" => (seed.now + 60).to_i))
    expect(error).to be(false), text
    datapoints = YAML.safe_load(text).fetch("datapoints").sort_by { |p| p["timestamp"] }
    expect(datapoints.map { |p| [p["timestamp"], p["maximum"]] })
      .to eq([[iso[first[0]], 41.5], [iso[second[0]], 87.25]])

    # Nested structures three deep (GetMetricData), keys in snake_case.
    metric = { "namespace" => "AWS/EC2", "metric_name" => "CPUUtilization",
               "dimensions" => [{ "name" => "AutoScalingGroupName", "value" => seed.group }] }
    query = { "id" => "cpu", "return_data" => true,
              "metric_stat" => { "metric" => metric, "period" => 60, "stat" => "Maximum" } }
    error, text = read.call("cloudwatch", "GetMetricData",
                            "metric_data_queries" => [query], "scan_by" => "TimestampAscending",
                            "start_time" => window["StartTime"], "end_time" => window["EndTime"])
    expect(error).to be(false), text
    expect(YAML.safe_load(text).dig("metric_data_results", 0, "values")).to eq([41.5, 87.25])

    # ECS in its own camelCase, and a target group by ARN with a list of target structures.
    error, text = read.call("ecs", "DescribeServices", "cluster" => seed.cluster, "services" => %w[web batch],
                                                       "include" => ["TAGS"])
    expect(error).to be(false), text
    expect(YAML.safe_load(text).fetch("services").pluck("service_name")).to contain_exactly("web", "batch")
    error, text = read.call("elasticloadbalancingv2", "DescribeTargetHealth",
                            "TargetGroupArn" => seed.target_group_arn,
                            "Targets" => [{ "Id" => seed.web_instance, "Port" => 8080 }])
    expect(error).to be(false), text
    expect(text).to include("id: #{seed.web_instance}", "port: 8080")
    error, text = read.call("autoscaling", "DescribeAutoScalingGroups", "AutoScalingGroupNames" => [seed.group])
    expect([error, YAML.safe_load(text).dig("auto_scaling_groups", 0, "desired_capacity")]).to eq([false, 4])
    error, text = read.call("rds", "DescribeDBInstances", "DBInstanceIdentifier" => seed.db)
    expect([error, YAML.safe_load(text).dig("db_instances", 0, "db_instance_identifier")]).to eq([false, seed.db])

    # A list of maps and nested timestamps (AWS Health) is built and sent; Floci has no Health.
    error, text = read.call("health", "DescribeEvents",
                            "filter" => { "tags" => [{ "team" => "payments" }], "eventStatusCodes" => ["open"],
                                          "startTimes" => [{ "from" => window["StartTime"] }] })
    expect(error).to be(true)
    expect(text).to start_with("aws health.DescribeEvents: ")

    # An emulator error comes back as the tool's error, with AWS's code.
    error, text = read.call("ec2", "DescribeInstances", "InstanceIds" => ["i-0e2e00000000000ff"])
    expect(error).to be(true)
    expect(text).to start_with("aws ec2.DescribeInstances: InvalidInstanceID.NotFound: ")

    fake_llm.open_gate(gate)
    expect(wait_for_workflow(reply.body.fetch("workflow_id"))["status"]).to eq("succeeded")
  end

  # ---- helpers

  # The next approval the run waits for (one not in `seen`, which it joins).
  define_method(:next_request) do |run_id, seen|
    row = E2E.wait_until(timeout_ms: 90_000, message: "run #{run_id} waiting for approval #{seen.size + 1}") do
      run_row(run_id)&.status == "waiting_approval" &&
        Registry::Approval.where(run_id: run_id).where.not(request_id: seen).first
    end
    seen << row.request_id
    store.find_approval(row.request_id).request
  end

  define_method(:approve) do |request|
    reply = gateway.signal(request.run_id, "approval", { "request_id" => request.id, "approved" => true,
                                                         "approver" => "e2e-oncall" })
    expect(reply.status).to be < 300
  end

  define_method(:tool_results) do |run_id|
    transcript(run_id).select { |m| m.role == "tool" }.map(&:content)
  end

  # [desired, instance count] of the seeded group, read from the emulator.
  define_method(:group_state) do
    group = seed.client(Aws::AutoScaling::Client).describe_auto_scaling_groups(auto_scaling_group_names: [seed.group])
                .auto_scaling_groups.first
    [group.desired_capacity, group.instances.size]
  end

  define_method(:instances_named) do |name|
    seed.client(Aws::EC2::Client).describe_instances(filters: [{ name: "tag:Name", values: [name] }])
        .reservations.flat_map(&:instances)
  end

  define_method(:task_container) do |family|
    seed.client(Aws::ECS::Client).describe_task_definition(task_definition: family)
        .task_definition.container_definitions.first
  end

  # The idempotency token Fleet::MCP::Aws::Scope#idempotency_token derives for a tool call.
  define_method(:token_for) do |run_id, call_id, operation|
    hex = Digest::SHA256.hexdigest("fleet/#{run_id}/#{call_id}/#{operation}")
    "#{hex[0, 8]}-#{hex[8, 4]}-#{hex[12, 4]}-#{hex[16, 4]}-#{hex[20, 12]}"
  end

  define_method(:mount_bearer) do |run_id, plan|
    bearer, digest = Fleet::Registry::MountTokens.mint
    store.mount_tokens.issue(Fleet::Registry::MountTokenRecord.new(digest: digest, run_id: run_id, plan: plan,
                                                                   created_at: Time.now.utc.iso8601))
    bearer
  end

  # One `call` through the aws mount, with the pinned arguments the sandbox adds (region,
  # account, the allowlist); [isError, text].
  define_method(:mount_call) do |bearer, service, operation, params|
    uri = URI("#{stack.gateway_url}/mcp/aws")
    headers = { "Content-Type" => "application/json", "Accept" => "application/json, text/event-stream",
                "Authorization" => "Bearer #{bearer}", "X-Fleet-Tool-Call" => "toolu_spec_#{SecureRandom.hex(4)}",
                "X-Fleet-Idempotency-Key" => "spec-#{SecureRandom.hex(4)}" }
    request = Net::HTTP::Post.new(uri, headers)
    arguments = pins.merge("allow" => call_allowlist, "service" => service, "operation" => operation,
                           "params" => params)
    request.body = JSON.generate(jsonrpc: "2.0", id: 1, method: "tools/call",
                                 params: { name: "call", arguments: arguments })
    result = JSON.parse(Net::HTTP.start(uri.host, uri.port) { |http| http.request(request) }.body).fetch("result")
    [result["isError"] == true, result.dig("content", 0, "text").to_s]
  end

  define_method(:call_allowlist) do
    agent = YAML.safe_load_file(File.expand_path("fixtures/tool_services/agents/e2e-aws-emulator/agent.yaml", __dir__))
    agent.dig("spec", "tools", "mcp", 0, "constraints", "call", "allow")
  end

  define_method(:agent_dir) do
    dir = File.join(stack.work_dir, "aws-emulator", agent_name)
    FileUtils.rm_rf(dir)
    FileUtils.mkdir_p(File.dirname(dir))
    FileUtils.cp_r(File.expand_path("fixtures/tool_services/agents/e2e-aws-emulator", __dir__), dir)
    path = File.join(dir, "agent.yaml")
    agent = YAML.safe_load_file(path)
    agent["metadata"]["name"] = agent_name
    File.write(path, YAML.dump(agent))
    dir
  end

  # Dev Vault's AWS engine with the seeding keys as root keys, assuming one emulator role per
  # credential at the emulator's STS (reached from Vault's container on the compose network).
  define_method(:configure_aws) do
    begin
      vault.sys.mount("aws", "aws")
    rescue Vault::HTTPClientError => e
      raise unless e.message.include?("path is already in use")
    end
    url = stack.aws_emulator_url_for_vault
    vault.logical.write("aws/config/root", access_key: E2E::AwsEmulator::ACCOUNT,
                                           secret_key: E2E::AwsEmulator::Seed::SECRET, region: "us-east-1",
                                           sts_region: "us-east-1", sts_endpoint: url, iam_endpoint: url)
    E2E::AwsEmulator::Seed::ROLES.each do |name|
      vault.logical.write("aws/roles/#{name}", credential_type: "assumed_role",
                                               role_arns: ["arn:aws:iam::#{E2E::AwsEmulator::ACCOUNT}:role/#{name}"],
                                               default_sts_ttl: 900, max_sts_ttl: 3600)
    end
  end

  define_method(:script) do
    group = seed.group
    { "name" => "aws-emulator",
      "responses" => [
        { "match" => { "contains" => "Trigger source" }, "text" => "Scaling out first.",
          "tool_calls" => [{ "id" => "toolu_scale", "name" => "aws__set_desired_capacity",
                             "arguments" => { "name" => group, "desired_capacity" => 4 } }] },
        { "match" => { "tool" => "aws__set_desired_capacity" }, "text" => "Reading the account.",
          "tool_calls" => reads(group) },
        { "match" => { "tool" => "aws__describe" }, "text" => "Launching one more.",
          "tool_calls" => [{ "id" => "toolu_launch", "name" => "aws__call",
                             "arguments" => { "service" => "ec2", "operation" => "RunInstances",
                                              "params" => launch_params } }] },
        { "match" => { "tool" => "aws__call", "tool_result" => "reservation_id" }, "text" => "Registering.",
          "tool_calls" => [{ "id" => "toolu_register", "name" => "aws__call",
                             "arguments" => { "service" => "ecs", "operation" => "RegisterTaskDefinition",
                                              "params" => task_params } }] },
        { "match" => { "tool" => "aws__call", "tool_result" => "task_definition_arn" }, "hold" => gate,
          "text" => "Scaled, read, launched and registered." }
      ] }
  end

  define_method(:reads) do |group|
    describe = ->(args) { { "name" => "aws__describe", "arguments" => args } }
    [{ "name" => "aws__cloudwatch_metrics",
       "arguments" => { "namespace" => "AWS/EC2", "metric_name" => "CPUUtilization",
                        "dimensions" => { "AutoScalingGroupName" => group } } },
     { "name" => "aws__cloudwatch_alarms", "arguments" => { "name_prefix" => "e2e-#{suffix}-" } },
     { "name" => "aws__cloudtrail_events", "arguments" => { "attribute" => "EventName", "value" => "RunInstances" } },
     describe.call("kind" => "ec2_instances"),
     describe.call("kind" => "rds_instances", "ids" => [seed.db]),
     describe.call("kind" => "ecs_services", "cluster" => seed.cluster),
     describe.call("kind" => "autoscaling_groups", "ids" => [group]),
     describe.call("kind" => "target_health", "target_group" => seed.target_group)]
  end

  define_method(:launch_params) do
    { "ImageId" => E2E::AwsEmulator::Seed::IMAGE, "InstanceType" => "t3.micro", "MinCount" => 1, "MaxCount" => 1,
      "TagSpecifications" => [{ "ResourceType" => "instance",
                                "Tags" => [{ "Key" => "Name", "Value" => "call-#{suffix}" },
                                           { "Key" => "team", "Value" => "payments" }] }],
      "MetadataOptions" => { "HttpTokens" => "required" } }
  end

  define_method(:task_params) do
    { "family" => "web-#{suffix}", "tags" => [{ "key" => "team", "value" => "payments" }],
      "container_definitions" => [{
        "name" => "web", "image" => "public.ecr.aws/nginx/nginx:1.27", "memory" => 128,
        "port_mappings" => [{ "container_port" => 8080, "protocol" => "tcp" }],
        "environment" => [{ "name" => "MODE", "value" => "e2e" }],
        "docker_labels" => { "team" => "payments", "com.example.tier" => "web" },
        "log_configuration" => { "log_driver" => "awslogs",
                                 "options" => { "awslogs-group" => "/e2e/web", "awslogs-region" => "us-east-1" } }
      }] }
  end
end
