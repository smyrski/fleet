# typed: false
# frozen_string_literal: true

require "support/aws_service"

RSpec.describe Fleet::MCP::Aws::Server do
  let(:store) { Fleet::Registry::MemoryStore.new }
  let(:plan) { AwsService.plan }
  let(:leased) { [] }
  let(:credentials) do
    instance_double(Fleet::MCP::ServiceCredentials).tap do |double|
      allow(double).to receive(:lease) do |_run, spec|
        leased << spec.name
        AwsService.lease(spec)
      end
    end
  end
  let(:stubs) { AwsService::Stubs.new.tap(&:identity) }
  let(:now) { Time.utc(2026, 11, 13, 12) }
  let(:config) do
    Fleet::MCP::Aws::Config.new(regions: %w[us-east-1 eu-west-1], connect: stubs.connect,
                                endpoints: { "default" => "http://aws.test", "sts" => "http://sts.test" })
  end
  let(:mcp) { described_class.new(config: config, clock: -> { now }).build }

  define_method(:context) do |call_id: "toolu_1", token: nil, key: "run_1:3:toolu_1", plan: self.plan|
    call = Fleet::MCP::RunContext::CallInfo.new(id: call_id, approval_token: token, idempotency_key: key)
    Fleet::MCP::RunContext.new(run_id: "run_1", server: "aws", plan: plan, call: call, store: store,
                               credentials: credentials, clock: -> { now })
  end

  # A token for `call_id` as control issues it for a granted approval.
  define_method(:approve) do |tool, args, call_id: "toolu_1"|
    token, digest = Fleet::Registry::ApprovalTokens.mint
    store.approval_tokens.issue(Fleet::Registry::ApprovalTokenRecord.new(
                                  digest: digest, approval_id: "run_1:3:#{call_id}", run_id: "run_1",
                                  call_id: call_id, tool: tool, issued_at: "2026-11-13T11:00:00Z",
                                  expires_at: "2026-11-13T13:00:00Z",
                                  args_digest: Fleet::Registry::ApprovalTokens.args_digest(args, pins(tool).keys)
                                ))
    token
  end

  define_method(:pins) { |tool, p = plan| p.tools.find { |t| t.name == "aws__#{tool}" }&.pinned_arguments || {} }

  define_method(:call) do |tool, args = {}, ctx: context|
    full = pins(tool, ctx.plan).merge(args)
    request = { jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: tool, arguments: full } }
    result = JSON.parse(mcp.handle_json(request.to_json, auth_info: ctx))["result"]
    [result["isError"] == true, result.dig("content", 0, "text")]
  end

  define_method(:group) do |name: "checkout", desired: 2, min: 1, max: 6, tags: [{ key: "team", value: "payments" }]|
    { auto_scaling_group_name: name, min_size: min, max_size: max, desired_capacity: desired,
      default_cooldown: 300, availability_zones: %w[us-east-1a us-east-1b], health_check_type: "ELB",
      created_time: now, tags: tags,
      auto_scaling_group_arn: "arn:aws:autoscaling:us-east-1:#{AwsService::ACCOUNT}:autoScalingGroup:x:" \
                              "autoScalingGroupName/#{name}",
      instances: [{ instance_id: "i-1", availability_zone: "us-east-1a", lifecycle_state: "InService",
                    health_status: "Healthy", protected_from_scale_in: false },
                  { instance_id: "i-2", availability_zone: "us-east-1b", lifecycle_state: "Pending",
                    health_status: "Healthy", protected_from_scale_in: false }] }
  end

  describe "the catalog's tools" do
    it "serves every catalog tool, with the catalog's schemas open to injected pins" do
      listed = JSON.parse(mcp.handle_json({ jsonrpc: "2.0", id: 1, method: "tools/list" }.to_json))
      tools = listed.dig("result", "tools").to_h { |t| [t["name"], t] }
      expect(tools.keys).to eq(AwsService::CATALOG.dig("spec", "tools").keys)
      expect(tools.values.map { |t| t["inputSchema"].key?("additionalProperties") }.uniq).to eq([false])
    end

    it "serves runs only, and refuses a tool the run was not given" do
      request = { jsonrpc: "2.0", id: 1, method: "tools/call",
                  params: { name: "describe", arguments: { kind: "ec2_instances" } } }
      result = JSON.parse(mcp.handle_json(request.to_json))["result"]
      expect([result["isError"],
              result.dig("content", 0, "text")]).to eq([true, "this tool serves runs only, through the platform mount"])
      bare = Factories.run_plan(mcp_servers: plan.mcp_servers, credentials: plan.credentials)
      expect(call("describe", { "kind" => "ec2_instances" }, ctx: context(plan: bare)))
        .to eq([true, "run run_1 may not call aws.describe"])
    end
  end

  describe ".from_env" do
    it "needs AWS regions, takes endpoint overrides and an output cap" do
      expect { described_class.from_env({}) }.to raise_error(Fleet::MCP::Aws::Error, /FLEET_AWS_REGIONS/)
      expect { described_class.from_env("FLEET_AWS_REGIONS" => "us-east-1, mars") }
        .to raise_error(Fleet::MCP::Aws::Error, "FLEET_AWS_REGIONS: mars is not an AWS region")
      built = described_class.from_env("FLEET_AWS_REGIONS" => "us-east-1,eu-west-1", "FLEET_AWS_MAX_BYTES" => "100",
                                       "FLEET_AWS_ENDPOINTS" => '{"default":"http://a","sts":"http://s"}')
      expect(built.instance_variable_get(:@config).endpoints).to eq("default" => "http://a", "sts" => "http://s")
      expect(built.instance_variable_get(:@config).regions).to eq(%w[us-east-1 eu-west-1])
      expect(built.instance_variable_get(:@max_bytes)).to eq(100)
      expect(described_class.endpoints(" ")).to eq({})
    end

    it "refuses endpoint overrides that are not service => URL" do
      ['{"ec2": 1}', "[]", "{", '{"s3":"http://x"}'].each do |raw|
        expect { described_class.endpoints(raw) }.to raise_error(Fleet::MCP::Aws::Error, /FLEET_AWS_ENDPOINTS/)
      end
    end
  end

  describe "region, account and credentials" do
    before do
      stubs["cloudwatch"].stub_responses(:describe_alarms, metric_alarms: [], composite_alarms: [])
    end

    it "signs with the read lease's STS keys in the pinned region, and asks STS who it is once per key" do
      2.times { expect(call("cloudwatch_alarms")).to eq([false, "(none)"]) }
      expect(leased).to eq(%w[aws-ro aws-ro])
      expect(stubs.requests("sts", :get_caller_identity).size).to eq(1)
      service_name, options = stubs.built.find { |s, _| s == "cloudwatch" }
      expect([service_name, options[:region], options[:endpoint]]).to eq(["cloudwatch", "us-east-1", "http://aws.test"])
      expect(options[:credentials].access_key_id).to eq("ASIAAWSRO")
      expect(options[:credentials].session_token).to eq("session-aws-ro")
      expect(options[:ignore_configured_endpoint_urls]).to be(true)
      expect(stubs.built.find { |s, _| s == "sts" }.last[:endpoint]).to eq("http://sts.test")
    end

    it "asks STS at the default endpoint when STS has no override of its own" do
      only_default = Fleet::MCP::Aws::Config.new(regions: %w[us-east-1], connect: stubs.connect,
                                                 endpoints: { "default" => "http://aws.test" })
      server = described_class.new(config: only_default, clock: -> { now }).build
      request = { jsonrpc: "2.0", id: 1, method: "tools/call",
                  params: { name: "cloudwatch_alarms", arguments: pins("cloudwatch_alarms") } }
      result = JSON.parse(server.handle_json(request.to_json, auth_info: context))["result"]
      expect(result["isError"]).to be(false)
      expect(stubs.built.find { |s, _| s == "sts" }.last[:endpoint]).to eq("http://aws.test")
    end

    it "refuses a region outside the agent's, the platform's or the credential's" do
      enum = AwsService.plan(pins: {}, enums: { "region" => %w[us-east-1 ap-south-1] })
      expect(call("cloudwatch_alarms", { "region" => "eu-west-1" }, ctx: context(plan: enum)))
        .to eq([true, 'aws.cloudwatch_alarms: region must be one of ["us-east-1","ap-south-1"]'])
      expect(call("cloudwatch_alarms", { "region" => "ap-south-1" }, ctx: context(plan: enum)))
        .to eq([true, "aws.cloudwatch_alarms: region ap-south-1 is not served by this platform (us-east-1, eu-west-1)"])
      expect(call("cloudwatch_alarms", {}, ctx: context(plan: enum)))
        .to eq([true, "aws.cloudwatch_alarms: region is required (one of us-east-1, ap-south-1)"])
      pinned = AwsService.plan(region: "eu-west-1")
      expect(call("cloudwatch_alarms", {}, ctx: context(plan: pinned)))
        .to eq([true, "aws.cloudwatch_alarms: region us-east-1 differs from credential aws-ro's region eu-west-1"])
      elsewhere = AwsService.plan(pins: {}, enums: { "region" => ["us-east-1"] }, region: "eu-west-1")
      expect(call("cloudwatch_alarms", {}, ctx: context(plan: elsewhere)))
        .to eq([true, "aws.cloudwatch_alarms: region eu-west-1 is not one this agent may use (us-east-1)"])
    end

    it "defaults to the credential's region, the agent's only one or the platform's only one" do
      free = AwsService.plan(pins: {}, region: "eu-west-1")
      expect(call("cloudwatch_alarms", {}, ctx: context(plan: free)).first).to be(false)
      one = AwsService.plan(pins: {}, enums: { "region" => ["us-east-1"] })
      expect(call("cloudwatch_alarms", {}, ctx: context(plan: one)).first).to be(false)
      expect(stubs.built.filter_map { |s, o| o[:region] if s == "cloudwatch" }).to eq(%w[eu-west-1 us-east-1])
      none = AwsService.plan(pins: {})
      expect(call("cloudwatch_alarms", {}, ctx: context(plan: none)).last).to include("region is required")
      config.regions.replace(["us-east-1"])
      expect(call("cloudwatch_alarms", {}, ctx: context(plan: none)).first).to be(false)
      expect(call("cloudwatch_alarms", { "region" => "us-east-9" }, ctx: context(plan: none)).last)
        .to include("region us-east-9 is not served by this platform")
    end

    it "refuses a credential of another account than the agent pinned" do
      other = AwsService.plan(pins: { "region" => "us-east-1", "account" => "999988887777" })
      expect(call("cloudwatch_alarms", {}, ctx: context(plan: other)))
        .to eq([true, "aws.cloudwatch_alarms: credential aws-ro is for account 111122223333, not this agent's " \
                      "(999988887777)"])
      listed = AwsService.plan(enums: { "account" => %w[111122223333 999988887777] })
      expect(call("cloudwatch_alarms", {}, ctx: context(plan: listed)).first).to be(false)
      expect(call("cloudwatch_alarms", { "account" => "999988887777" }, ctx: context(plan: listed)).last)
        .to include("is for account 111122223333, not this agent's (999988887777)")
    end

    it "answers a lease without STS keys and an STS failure as tool errors" do
      allow(credentials).to receive(:lease) do |_run, spec|
        Fleet::MCP::Lease.new(name: spec.name, engine: "aws", fields: { "access_key_id" => "A" })
      end
      expect(call("cloudwatch_alarms")).to eq([true, "aws credential aws-ro lease lacks STS keys"])
      allow(credentials).to receive(:lease) { |_run, spec| AwsService.lease(spec) }
      stubs["sts"].stub_responses(:get_caller_identity, "ExpiredToken")
      expect(call("cloudwatch_alarms").last).to start_with("aws sts.GetCallerIdentity: ExpiredToken:")
    end
  end

  describe "cloudwatch_metrics" do
    let(:points) do
      { metric_data_results: [{ id: "m", label: "CPUUtilization", status_code: "Complete",
                                timestamps: [now - 120, now - 60], values: [12.5, 3.0] }] }
    end

    it "prints one row per point, values as CloudWatch returned them, on a period for about 60 points" do
      stubs["cloudwatch"].stub_responses(:get_metric_data, points)
      error, text = call("cloudwatch_metrics", { "namespace" => "AWS/EC2", "metric_name" => "CPUUtilization",
                                                 "dimensions" => { "AutoScalingGroupName" => "checkout" } })
      expect(error).to be(false)
      expect(text).to eq(<<~TEXT.chomp)
        AWS/EC2 CPUUtilization {AutoScalingGroupName=checkout} Average, period 60s, 2026-11-13T11:00:00Z to 2026-11-13T12:00:00Z
        CPUUtilization: 2 points
        2026-11-13T11:58:00Z  12.5
        2026-11-13T11:59:00Z  3.0
      TEXT
      query = stubs.requests("cloudwatch", :get_metric_data).first
      expect(query[:metric_data_queries].first[:metric_stat])
        .to eq(metric: { namespace: "AWS/EC2", metric_name: "CPUUtilization",
                         dimensions: [{ name: "AutoScalingGroupName", value: "checkout" }] },
               period: 60, stat: "Average")
      expect(query).to include(scan_by: "TimestampAscending", max_datapoints: 5000)
    end

    it "takes an expression, widens a period that would give too many points, and notes partial data" do
      results = (1..22).map do |i|
        { id: "q#{i}", label: "s#{i}", status_code: "PartialData", timestamps: [now], values: [1.0],
          messages: [{ code: "MaxDatapoints", value: "too many" }] }
      end
      stubs["cloudwatch"].stub_responses(:get_metric_data, metric_data_results: results, next_token: "more")
      _, text = call("cloudwatch_metrics", { "expression" => "SEARCH('x', 'Average')", "period" => 60,
                                             "start" => "1d", "end" => now.iso8601 })
      expect(text).to start_with("expression SEARCH('x', 'Average'), period 360s, 2026-11-12T12:00:00Z to")
      expect(text).to include("(period widened from 60s to 360s to keep at most 250 points per series)",
                              "s1 (PartialData): 1 points", "note: too many", "(2 more series not shown)",
                              "(more data: narrow the range)")
      expect(stubs.requests("cloudwatch", :get_metric_data).first[:metric_data_queries])
        .to eq([{ id: "q", expression: "SEARCH('x', 'Average')", period: 360, return_data: true }])
    end

    it "keeps a period that fits, picks longer default periods for longer ranges, and says when there is no data" do
      stubs["cloudwatch"].stub_responses(:get_metric_data, metric_data_results: [])
      expect(call("cloudwatch_metrics", { "namespace" => "N", "metric_name" => "M", "period" => 30, "stat" => "p99",
                                          "start" => (now.to_i - 600).to_s }).last)
        .to eq("N M {} p99, period 30s, 2026-11-13T11:50:00Z to 2026-11-13T12:00:00Z\n(no data)")
      expect(call("cloudwatch_metrics", { "namespace" => "N", "metric_name" => "M", "start" => "7d" }).last)
        .to include("period 10080s")
    end

    it "refuses bad periods, ranges, times and a missing metric" do
      expect(call("cloudwatch_metrics", { "namespace" => "N", "metric_name" => "M", "period" => 90 }).last)
        .to eq("aws.cloudwatch_metrics: period must be 1, 5, 10, 30 or a multiple of 60 seconds")
      expect(call("cloudwatch_metrics", { "namespace" => "N", "metric_name" => "M", "start" => "0m" }).last)
        .to eq("aws.cloudwatch_metrics: start must be before end")
      expect(call("cloudwatch_metrics", { "namespace" => "N", "metric_name" => "M", "start" => "yesterday" }).last)
        .to include('"yesterday" is not a time')
      expect(call("cloudwatch_metrics", { "namespace" => "N" }).last)
        .to eq("aws.cloudwatch_metrics: give namespace and metric_name (or an expression)")
    end
  end

  describe "cloudwatch_alarms" do
    it "lists metric, metric math and composite alarms in a state as rows" do
      stubs["cloudwatch"].stub_responses(
        :describe_alarms,
        metric_alarms: [{ alarm_name: "checkout-5xx", state_value: "ALARM", namespace: "AWS/ApplicationELB",
                          metric_name: "HTTPCode_Target_5XX_Count", statistic: "Sum",
                          dimensions: [{ name: "LoadBalancer", value: "app/checkout" }],
                          comparison_operator: "GreaterThanThreshold", threshold: 10.0, evaluation_periods: 3,
                          period: 60, state_updated_timestamp: now, state_reason: "Threshold\ncrossed" },
                        { alarm_name: "math", state_value: "ALARM", comparison_operator: "LessThanLowerThreshold",
                          threshold: 1.0, evaluation_periods: 1, period: 300, metrics: [{ id: "a" }, { id: "b" }],
                          state_updated_timestamp: now, state_reason: "r" }],
        composite_alarms: [{ alarm_name: "all", state_value: "ALARM", alarm_rule: "ALARM(checkout-5xx)",
                             state_updated_timestamp: now, state_reason: "x" * 200 }]
      )
      _, text = call("cloudwatch_alarms", { "state" => "any", "name_prefix" => "check", "limit" => 100 })
      lines = text.lines.map(&:rstrip)
      expect(lines[0].split).to eq(%w[STATE NAME WATCHES CONDITION SINCE REASON])
      expect(lines[1].split(/\s{2,}/))
        .to eq(["ALARM", "checkout-5xx", "AWS/ApplicationELB HTTPCode_Target_5XX_Count {LoadBalancer=app/checkout} Sum",
                "> 10.0 for 3x60s", "2026-11-13T12:00:00Z", "Threshold crossed"])
      expect(lines[2]).to include("metric math (2 metrics)", "LessThanLowerThreshold 1.0 for 1x300s")
      expect(lines[3]).to include("composite", "ALARM(checkout-5xx)", "#{'x' * 160}...")
      expect(stubs.requests("cloudwatch", :describe_alarms).first)
        .to eq(alarm_types: %w[MetricAlarm CompositeAlarm], max_records: 100, alarm_name_prefix: "check")
    end

    it "asks for ALARM by default" do
      stubs["cloudwatch"].stub_responses(:describe_alarms, {})
      call("cloudwatch_alarms")
      expect(stubs.requests("cloudwatch", :describe_alarms).first).to include(state_value: "ALARM", max_records: 50)
    end
  end

  describe "cloudtrail_events" do
    let(:event) do
      { event_id: "e1", event_name: "UpdateService", event_time: now, event_source: "ecs.amazonaws.com",
        username: "deploy-bot", resources: [{ resource_type: "AWS::ECS::Service", resource_name: "checkout" }],
        cloud_trail_event: '{"errorCode":"AccessDenied"}' }
    end

    it "pages LookupEvents up to the limit, for one attribute, with error codes from the record" do
      stubs["cloudtrail"].stub_responses(
        :lookup_events,
        [{ events: [event] * 2, next_token: "t1" },
         { events: [event.merge(cloud_trail_event: "not json"), event.merge(cloud_trail_event: "[]")],
           next_token: "t2" }]
      )
      _, text = call("cloudtrail_events", { "attribute" => "ResourceName", "value" => "checkout", "limit" => 4,
                                            "since" => "2h" })
      lines = text.lines.map(&:rstrip)
      expect(lines.size).to eq(5)
      expect(lines[1].split).to eq(%w[2026-11-13T12:00:00Z UpdateService ecs deploy-bot Service:checkout AccessDenied])
      expect(lines[3..4]).to all(end_with("Service:checkout  -"))
      requests = stubs.requests("cloudtrail", :lookup_events)
      expect(requests.map { |r| [r[:max_results], r[:next_token]] }).to eq([[4, nil], [2, "t1"]])
      expect(requests.first[:lookup_attributes]).to eq([{ attribute_key: "ResourceName", attribute_value: "checkout" }])
      expect(requests.first[:start_time]).to eq(now - 7200)
    end

    it "stops at the last page, and needs a value with an attribute" do
      stubs["cloudtrail"].stub_responses(:lookup_events, events: [])
      expect(call("cloudtrail_events").last).to eq("(none)")
      expect(call("cloudtrail_events", { "attribute" => "Username" }).last)
        .to eq("aws.cloudtrail_events: value is required with attribute")
    end
  end

  describe "health_events" do
    let(:event) do
      { arn: "arn:aws:health:us-east-1::event/EC2/X/1", service: "EC2", event_type_code: "AWS_EC2_OPERATIONAL_ISSUE",
        region: "eu-west-1", start_time: now, last_updated_time: now, status_code: "open" }
    end

    it "lists events for the call's region and global services from the us-east-1 endpoint" do
      stubs["health"].stub_responses(:describe_events, events: [event])
      _, text = call("health_events", { "region" => "eu-west-1", "service" => "ec2", "status" => ["closed"] },
                     ctx: context(plan: AwsService.plan(pins: {})))
      expect(text).to match(/open\s+EC2\s+AWS_EC2_OPERATIONAL_ISSUE\s+eu-west-1/)
      expect(stubs.requests("health", :describe_events).first)
        .to eq(filter: { regions: %w[eu-west-1 global], event_status_codes: ["closed"], services: ["EC2"] },
               max_results: 50)
      expect(stubs.built.find { |s, _| s == "health" }.last[:region]).to eq("us-east-1")
    end

    it "describes one event in the region, and refuses one elsewhere" do
      stubs["health"].stub_responses(
        :describe_event_details,
        [{ successful_set: [{ event: event.merge(region: "us-east-1"),
                              event_description: { latest_description: "We are investigating." } }] },
         { successful_set: [{ event: event }] }, { successful_set: [] },
         { successful_set: [{ event: event.merge(region: "global") }] }]
      )
      arn = event[:arn]
      expect(call("health_events", { "event_arn" => arn }).last)
        .to eq("open EC2 AWS_EC2_OPERATIONAL_ISSUE (us-east-1)\nstart 2026-11-13T12:00:00Z, updated " \
               "2026-11-13T12:00:00Z\nWe are investigating.")
      expect(call("health_events", { "event_arn" => arn }).last)
        .to eq("aws.health_events: event #{arn} is in eu-west-1, outside region us-east-1")
      expect(call("health_events", { "event_arn" => arn }).last).to eq("aws.health_events: no event #{arn}")
      expect(call("health_events", { "event_arn" => arn }).last).to end_with("(global)\nstart 2026-11-13T12:00:00Z, " \
                                                                             "updated 2026-11-13T12:00:00Z\n")
    end

    it "says plainly when the account has no support plan for AWS Health, and passes other errors on" do
      stubs["health"].stub_responses(:describe_events, %w[SubscriptionRequiredException ThrottlingException])
      expect(call("health_events").last)
        .to eq("aws.health_events: the AWS Health API needs a Business, Enterprise On-Ramp or Enterprise Support " \
               "plan, and account 111122223333 has none (SubscriptionRequiredException)")
      expect(call("health_events").last).to start_with("aws health.DescribeEvents: ThrottlingException")
    end
  end

  describe "describe" do
    let(:pinned) { AwsService.plan(resources: { "tags" => { "team" => "payments" } }) }

    it "lists EC2 instances as rows, asking EC2 to filter by the pinned tags" do
      instance = { instance_id: "i-1", instance_type: "m7g.large", launch_time: now, private_ip_address: "10.0.0.1",
                   state: { name: "running" }, placement: { availability_zone: "us-east-1a" },
                   tags: [{ key: "Name", value: "checkout-1" }, { key: "team", value: "payments" }] }
      stubs["ec2"].stub_responses(:describe_instances, reservations: [{ instances: [instance] }])
      _, text = call("describe", { "kind" => "ec2_instances", "limit" => 2 }, ctx: context(plan: pinned))
      expect(text.lines.last).to match(/i-1\s+checkout-1\s+running\s+m7g.large\s+us-east-1a\s+10.0.0.1\s+2026/)
      expect(stubs.requests("ec2", :describe_instances).first)
        .to eq(max_results: 5, filters: [{ name: "tag:team", values: ["payments"] }])
      call("describe", { "kind" => "ec2_instances", "ids" => ["i-1", ""] })
      expect(stubs.requests("ec2", :describe_instances).last).to eq(instance_ids: ["i-1"])
    end

    it "refuses a named resource outside the pins, and leaves unnamed ones out of a listing" do
      by_prefix = AwsService.plan(resources: { "arn_prefixes" => ["arn:aws:ec2:us-east-1:111122223333:instance/i-9"] })
      stubs["ec2"].stub_responses(:describe_instances, reservations: [{ instances: [{ instance_id: "i-1" }] }])
      expect(call("describe", { "kind" => "ec2_instances", "ids" => ["i-1"] }, ctx: context(plan: by_prefix)).last)
        .to eq("aws.describe: i-1 is outside this agent's resources (ARN prefixes " \
               "arn:aws:ec2:us-east-1:111122223333:instance/i-9)")
      expect(call("describe", { "kind" => "ec2_instances" }, ctx: context(plan: by_prefix)).last)
        .to eq("(none)\n(1 not shown: outside this agent's resources)")
    end

    it "lists RDS instances, one by id or a page of them" do
      db = { db_instance_identifier: "orders", db_instance_status: "available", db_instance_class: "db.r7g.large",
             engine: "postgres", engine_version: "17.6", multi_az: true, endpoint: { address: "orders.rds" },
             allocated_storage: 100, db_instance_arn: "arn:aws:rds:us-east-1:111122223333:db:orders",
             tag_list: [{ key: "team", value: "payments" }] }
      stubs["rds"].stub_responses(:describe_db_instances, db_instances: [db, db.merge(multi_az: false, endpoint: nil)])
      _, text = call("describe", { "kind" => "rds_instances", "ids" => ["orders"] }, ctx: context(plan: pinned))
      expect(text.lines[1]).to match(/orders\s+available\s+db.r7g.large\s+postgres 17.6\s+yes\s+orders.rds\s+100GiB/)
      expect(text.lines[2]).to include(" no ")
      call("describe", { "kind" => "rds_instances" })
      expect(stubs.requests("rds", :describe_db_instances).map(&:to_a).flatten(1))
        .to eq([[:db_instance_identifier, "orders"], [:max_records, 50]])
      expect(call("describe", { "kind" => "rds_instances", "ids" => %w[a b] }).last)
        .to eq("aws.describe: rds_instances takes at most one id")
    end

    it "lists an ECS cluster's services in batches, with their primary rollout" do
      arns = (1..12).map { |i| "arn:aws:ecs:us-east-1:111122223333:service/prod/s#{i}" }
      stubs["ecs"].stub_responses(:list_services, [{ service_arns: arns.first(10), next_token: "n" },
                                                   { service_arns: arns.drop(10) }])
      service = { service_name: "checkout", status: "ACTIVE", desired_count: 3, running_count: 2, pending_count: 1,
                  launch_type: "FARGATE", task_definition: "arn:aws:ecs:us-east-1:1:task-definition/checkout:42",
                  service_arn: arns.first, tags: [{ key: "team", value: "payments" }],
                  deployments: [{ status: "PRIMARY", rollout_state: "IN_PROGRESS" }, { status: "ACTIVE" }] }
      stubs["ecs"].stub_responses(:describe_services, [{ services: [service] * 10 },
                                                       { services: [service.merge(deployments: [])] * 2 }])
      _, text = call("describe", { "kind" => "ecs_services", "cluster" => "prod" }, ctx: context(plan: pinned))
      expect(text.lines[1].split(/\s{2,}/))
        .to eq(["checkout", "ACTIVE", "3", "2", "1", "FARGATE", "checkout:42", "IN_PROGRESS (2 deployments)\n"])
      expect(text.lines.last.rstrip).to end_with("checkout:42  -")
      expect(stubs.requests("ecs", :describe_services).map { |r| r[:services].size }).to eq([10, 2])
      expect(stubs.requests("ecs", :describe_services).first[:include]).to eq(["TAGS"])
    end

    it "names ECS services directly, reports failures, and needs a cluster" do
      stubs["ecs"].stub_responses(:describe_services,
                                  failures: [{ arn: "arn:aws:ecs:us-east-1:1:service/prod/gone", reason: "MISSING" }])
      expect(call("describe", { "kind" => "ecs_services", "cluster" => "prod", "ids" => ["gone"] }).last)
        .to eq("aws ecs.DescribeServices: arn:aws:ecs:us-east-1:1:service/prod/gone: MISSING")
      expect(stubs.requests("ecs", :list_services)).to eq([])
      expect(call("describe", { "kind" => "ecs_services" }).last).to eq("aws.describe: ecs_services needs a cluster")
    end

    it "lists Auto Scaling groups with their in-service instances" do
      stubs["autoscaling"].stub_responses(:describe_auto_scaling_groups, auto_scaling_groups: [group])
      _, text = call("describe", { "kind" => "autoscaling_groups", "ids" => ["checkout"] }, ctx: context(plan: pinned))
      expect(text.lines[1]).to match(%r{checkout\s+1\s+2\s+6\s+1/2\s+ELB\s+us-east-1a,us-east-1b})
      call("describe", { "kind" => "autoscaling_groups", "limit" => 200 })
      expect(stubs.requests("autoscaling", :describe_auto_scaling_groups))
        .to eq([{ max_records: 50, auto_scaling_group_names: ["checkout"] }, { max_records: 100 }])
    end

    it "shows a target group's target health, by name with its tags checked, or by ARN" do
      tg = "arn:aws:elasticloadbalancing:us-east-1:111122223333:targetgroup/checkout/abc"
      elb = stubs["elasticloadbalancingv2"]
      elb.stub_responses(:describe_target_groups,
                         [{ target_groups: [{ target_group_arn: tg }] }, { target_groups: [] }])
      team = [{ key: "team", value: "payments" }]
      elb.stub_responses(:describe_tags, [{ tag_descriptions: [{ resource_arn: tg, tags: team }] },
                                          { tag_descriptions: [] }])
      elb.stub_responses(:describe_target_health,
                         target_health_descriptions: [{ target: { id: "i-1", port: 8080,
                                                                  availability_zone: "us-east-1a" },
                                                        target_health: { state: "unhealthy", reason: "Target.Timeout",
                                                                         description: "Request timed out" } }, {}])
      _, text = call("describe", { "kind" => "target_health", "target_group" => "checkout" },
                     ctx: context(plan: pinned))
      expect(text.lines[0].chomp).to eq("target group #{tg}")
      expect(text.lines[2]).to match(/i-1\s+8080\s+us-east-1a\s+unhealthy\s+Target.Timeout\s+Request timed out/)
      expect(text.lines[3].split.uniq).to eq(["-"])
      expect(call("describe", { "kind" => "target_health", "target_group" => tg }).first).to be(false)
      expect(elb.api_requests.count { |r| r[:operation_name] == :describe_tags }).to eq(1)
      expect(call("describe", { "kind" => "target_health", "target_group" => tg }, ctx: context(plan: pinned)).last)
        .to eq("aws.describe: target group #{tg} is outside this agent's resources (tags team=payments)")
      expect(call("describe", { "kind" => "target_health", "target_group" => "nope" }).last)
        .to eq("aws.describe: no target group nope")
      expect(call("describe", { "kind" => "target_health" }).last)
        .to eq("aws.describe: target_health needs a target_group (ARN or name)")
    end

    it "refuses a target group outside the pins, and an unknown kind" do
      prefix = "arn:aws:elasticloadbalancing:us-east-1:1:targetgroup/x"
      other = AwsService.plan(resources: { "arn_prefixes" => [prefix] })
      expect(call("describe", { "kind" => "target_health", "target_group" => "arn:aws:e:us-east-1:1:tg/y" },
                  ctx: context(plan: other)).last)
        .to eq("aws.describe: target group arn:aws:e:us-east-1:1:tg/y is outside this agent's resources " \
               "(ARN prefixes arn:aws:elasticloadbalancing:us-east-1:1:targetgroup/x)")
      scope = Fleet::MCP::Aws::Scope.new(context: context, tool: "describe", args: { "kind" => "s3_buckets" },
                                         config: config)
      expect { Fleet::MCP::Aws::Describe.new.call(scope) }
        .to raise_error(Fleet::MCP::Aws::Error, /\Aaws.describe: kind must be one of ec2_instances/)
    end
  end

  describe "set_desired_capacity" do
    let(:args) { { "name" => "checkout", "desired_capacity" => 4 } }

    it "needs the call's approval token for the gated write credential" do
      expect(call("set_desired_capacity", args).last).to include("needs this call's approval token")
      expect(leased).to eq([])
    end

    it "sets the absolute capacity once per approval, with the write credential" do
      stubs["autoscaling"].stub_responses(:describe_auto_scaling_groups, auto_scaling_groups: [group])
      token = approve("set_desired_capacity", args)
      expect(call("set_desired_capacity", args, ctx: context(token: token)))
        .to eq([false, "Auto Scaling group checkout desired capacity set from 2 to 4 (min 1, max 6)"])
      expect(call("set_desired_capacity", args, ctx: context(token: token)))
        .to eq([false, "Auto Scaling group checkout desired capacity set from 2 to 4 (min 1, max 6)"])
      expect(stubs.requests("autoscaling", :set_desired_capacity))
        .to eq([{ auto_scaling_group_name: "checkout", desired_capacity: 4, honor_cooldown: false }])
      expect(leased).to eq(["aws-rw"])
      replay = call("set_desired_capacity", args, ctx: context(token: token, key: "run_1:3:toolu_1:other"))
      expect(replay.last).to include("not valid for this call")
    end

    it "skips a group that already has the capacity, and refuses one outside its bounds, pins or existence" do
      stubs["autoscaling"].stub_responses(:describe_auto_scaling_groups,
                                          [{ auto_scaling_group_names: nil, auto_scaling_groups: [group(desired: 4)] },
                                           { auto_scaling_groups: [group(max: 3)] }, { auto_scaling_groups: [] },
                                           { auto_scaling_groups: [group(tags: [])] }])
      open = AwsService.plan(gated: false, resources: { "tags" => { "team" => "payments" } })
      expect(call("set_desired_capacity", args, ctx: context(plan: open)).last)
        .to eq("Auto Scaling group checkout already has desired capacity 4; nothing changed")
      expect(call("set_desired_capacity", args, ctx: context(plan: open)).last)
        .to eq("aws.set_desired_capacity: 4 is outside Auto Scaling group checkout's min 1 and max 3")
      expect(call("set_desired_capacity", args, ctx: context(plan: open)).last)
        .to eq("aws.set_desired_capacity: no Auto Scaling group checkout")
      expect(call("set_desired_capacity", args, ctx: context(plan: open)).last)
        .to eq("aws.set_desired_capacity: Auto Scaling group checkout is outside this agent's resources " \
               "(tags team=payments)")
      expect(stubs.requests("autoscaling", :set_desired_capacity)).to eq([])
    end
  end

  describe "call" do
    let(:allowlist) { { "ec2" => %w[DescribeVolumes Describe* RunInstances], "autoscaling" => ["SetDesiredCapacity"] } }
    let(:open) { AwsService.plan(allow: allowlist) }

    it "is off without an allowlist, and refuses operations it does not list" do
      expect(call("call", { "service" => "ec2", "operation" => "DescribeVolumes" }).last)
        .to start_with("aws.call is off for this agent")
      refused = call("call", { "service" => "ec2", "operation" => "TerminateInstances" }, ctx: context(plan: open))
      expect(refused.last).to eq("aws.call: ec2.TerminateInstances is not in this agent's allowlist (ec2: " \
                                 "DescribeVolumes/Describe*/RunInstances; autoscaling: SetDesiredCapacity)")
      glob = AwsService.plan(allow: { "ec2" => ["*"] })
      expect(call("call", { "service" => "ec2", "operation" => "StopInstances" }, ctx: context(plan: glob)).last)
        .to include("ec2.StopInstances is not in this agent's allowlist")
    end

    it "runs a read with the read credential, mapping parameters in either spelling" do
      stubs["ec2"].stub_responses(:describe_snapshots, snapshots: [{ snapshot_id: "snap-1", start_time: now }])
      error, text = call("call", { "service" => "ec2", "operation" => "describe_snapshots",
                                   "params" => { "SnapshotIds" => ["snap-1"], "owner_ids" => ["self"],
                                                 "Filters" => [{ "Name" => "status", "Values" => ["completed"] }] } },
                         ctx: context(plan: open))
      expect(error).to be(false)
      expect(text).to include("snapshot_id: snap-1", "start_time: '2026-11-13T12:00:00Z'")
      expect(stubs.requests("ec2", :describe_snapshots).first)
        .to eq(snapshot_ids: ["snap-1"], owner_ids: ["self"], filters: [{ name: "status", values: ["completed"] }])
      expect(leased).to eq(["aws-ro"])
    end

    it "maps maps and timestamps, and refuses parameters the operation does not take" do
      allow_cw = AwsService.plan(allow: { "cloudwatch" => %w[GetMetricStatistics PutMetricData],
                                          "ecs" => ["TagResource"] })
      stubs["cloudwatch"].stub_responses(:get_metric_statistics, {})
      ctx = context(plan: allow_cw)
      args = { "service" => "cloudwatch", "operation" => "GetMetricStatistics",
               "params" => { "Namespace" => "N", "MetricName" => "M", "StartTime" => "2026-11-13T11:00:00Z",
                             "EndTime" => now.iso8601, "Period" => 60, "Statistics" => ["Sum"] } }
      expect(call("call", args, ctx: ctx).last).to eq("cloudwatch.GetMetricStatistics succeeded (empty answer)")
      expect(stubs.requests("cloudwatch", :get_metric_statistics).first[:start_time]).to eq(now - 3600)
      bad = lambda do |params, op = "GetMetricStatistics"|
        call("call", { "service" => "cloudwatch", "operation" => op, "params" => params }, ctx: ctx).last
      end
      expect(bad.call({ "Bogus" => 1 })).to start_with("aws.call: GetMetricStatistics has no member Bogus (members:")
      expect(bad.call({ "Statistics" => "Sum" })).to eq("aws.call: GetMetricStatistics.Statistics must be a list")
      expect(bad.call({ "StartTime" => "noon" }))
        .to eq("aws.call: GetMetricStatistics.StartTime must be an ISO 8601 time or Unix seconds")
      expect(bad.call({ "EndTime" => 1.5 }))
        .to eq("aws.call: GetMetricStatistics.EndTime must be an ISO 8601 time or Unix seconds")
      expect(bad.call({ "Dimensions" => ["x"] })).to eq("aws.call: GetMetricStatistics.Dimensions[0] must be an object")
      expect { Fleet::MCP::Aws::Params.convert(Aws::EC2::Client.api.operation(:run_instances).input, "x", "Op") }
        .to raise_error(Fleet::MCP::Aws::Error, "aws.call: Op must be an object")
      cbor = Fleet::MCP::Aws::Params
      map_ref = Aws::CloudWatch::Client.api.operation(:put_metric_data).input.shape.member(:entity_metric_data)
                                       .shape.member.shape.member(:entity).shape.member(:key_attributes)
      expect(cbor.member(map_ref, { "Type" => "Service" }, "p")).to eq("Type" => "Service")
      expect { cbor.member(map_ref, [], "p") }.to raise_error(Fleet::MCP::Aws::Error, "aws.call: p must be an object")
    end

    it "refuses an unknown service or operation" do
      scope = Fleet::MCP::Aws::Scope.new(context: context(plan: open), tool: "call", config: config,
                                         args: { "service" => "sts", "operation" => "GetCallerIdentity" })
      expect { Fleet::MCP::Aws::Call.new.call(scope) }
        .to raise_error(Fleet::MCP::Aws::Error, /\Aaws.call: service must be one of cloudwatch, cloudtrail, ec2/)
      expect(call("call", { "service" => "ec2", "operation" => "DescribeUnicorns" }, ctx: context(plan: open)).last)
        .to eq("aws.call: ec2 has no operation DescribeUnicorns")
      expect(call("call", { "service" => "ec2", "operation" => "" }, ctx: context(plan: open)).last)
        .to eq("aws.call: operation is required")
    end

    it "keeps ARNs in the call's region, account and pinned prefixes" do
      allowed = AwsService.plan(allow: { "elasticloadbalancingv2" => ["DescribeTargetHealth"] },
                                resources: { "arn_prefixes" => ["arn:aws:elasticloadbalancing:"] })
      stubs["elasticloadbalancingv2"].stub_responses(:describe_target_health, {})
      ctx = context(plan: allowed)
      health = lambda do |arn|
        call("call", { "service" => "elasticloadbalancingv2", "operation" => "DescribeTargetHealth",
                       "params" => { "TargetGroupArn" => arn } }, ctx: ctx).last
      end
      expect(health.call("arn:aws:elasticloadbalancing:us-east-1:111122223333:targetgroup/a/1"))
        .to eq("elasticloadbalancingv2.DescribeTargetHealth succeeded (empty answer)")
      expect(health.call("arn:aws:elasticloadbalancing:eu-west-1:111122223333:targetgroup/a/1"))
        .to include("is in region eu-west-1, not us-east-1")
      expect(health.call("arn:aws:elasticloadbalancing:us-east-1:999988887777:targetgroup/a/1"))
        .to include("is in account 999988887777, not 111122223333")
      expect(health.call("arn:aws:ec2:us-east-1:111122223333:volume/v"))
        .to eq("aws.call: arn:aws:ec2:us-east-1:111122223333:volume/v is outside this agent's resources " \
               "(ARN prefixes arn:aws:elasticloadbalancing:)")
    end

    it "runs a write once per approval, with an idempotency token from the run and tool call" do
      stubs["ec2"].stub_responses(:run_instances, instances: [{ instance_id: "i-new" }])
      args = { "service" => "ec2", "operation" => "RunInstances",
               "params" => { "ImageId" => "ami-1", "MinCount" => 1, "MaxCount" => 1 } }
      expect(call("call", args, ctx: context(plan: open)).last).to include("needs this call's approval token")
      token = approve("call", args)
      2.times do
        expect(call("call", args, ctx: context(plan: open, token: token)).last).to include("instance_id: i-new")
      end
      sent = stubs.requests("ec2", :run_instances)
      expect(sent.size).to eq(1)
      expect(sent.first[:client_token]).to match(/\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/)
      expect(sent.first[:client_token]).to eq(
        Fleet::MCP::Aws::Scope.new(context: context, tool: "call", args: {}, config: config)
                              .idempotency_token("ec2.RunInstances")
      )
      expect(leased).to eq(["aws-rw"])
    end

    it "sends no token without a tool call id, and refuses writes to an agent that excepts call from approval" do
      ungated = AwsService.plan(allow: allowlist, gated: false)
      stubs["autoscaling"].stub_responses(:set_desired_capacity, {})
      args = { "service" => "autoscaling", "operation" => "SetDesiredCapacity",
               "params" => { "AutoScalingGroupName" => "checkout", "DesiredCapacity" => 3 } }
      expect(call("call", args, ctx: context(plan: ungated, call_id: nil)).last)
        .to eq("autoscaling.SetDesiredCapacity succeeded (empty answer)")
      stubs["ec2"].stub_responses(:run_instances, {})
      call("call", { "service" => "ec2", "operation" => "RunInstances",
                     "params" => { "MinCount" => 1, "MaxCount" => 1 } }, ctx: context(plan: ungated, call_id: nil))
      # Without a tool call id there is nothing stable to derive from: the SDK's own random token goes.
      expect(stubs.requests("ec2", :run_instances).first[:client_token]).to match(/\A\h{8}-/)
      expect(Fleet::MCP::Aws::Scope.new(context: context(call_id: nil), tool: "call", args: {}, config: config)
                                   .idempotency_token("ec2.RunInstances")).to be_nil
      excepted = AwsService.plan(allow: allowlist, approved: [])
      expect(call("call", args, ctx: context(plan: excepted)).last)
        .to eq("aws.call: SetDesiredCapacity is a write and this agent excepts call from approval, so it may only read")
    end

    it "under resource pins, refuses writes it cannot check" do
      tagged = AwsService.plan(allow: allowlist, gated: false, resources: { "tags" => { "team" => "payments" } })
      args = { "service" => "autoscaling", "operation" => "SetDesiredCapacity",
               "params" => { "AutoScalingGroupName" => "checkout", "DesiredCapacity" => 3 } }
      expect(call("call", args, ctx: context(plan: tagged)).last)
        .to eq("aws.call: this agent pins resource tags, which call cannot check for a write")
      prefixed = AwsService.plan(allow: allowlist, gated: false,
                                 resources: { "arn_prefixes" => ["arn:aws:autoscaling:"] })
      expect(call("call", args, ctx: context(plan: prefixed)).last)
        .to eq("aws.call: this agent pins resources, so a write must name its target by ARN")
      ecs = AwsService.plan(allow: { "ecs" => ["UpdateService"] }, gated: false,
                            resources: { "arn_prefixes" => ["arn:aws:ecs:us-east-1:111122223333:service/prod/"] })
      stubs["ecs"].stub_responses(:update_service, service: { service_name: "checkout", desired_count: 2 })
      update = { "service" => "ecs", "operation" => "UpdateService",
                 "params" => { "Service" => "arn:aws:ecs:us-east-1:111122223333:service/prod/checkout",
                               "DesiredCount" => 2 } }
      expect(call("call", update, ctx: context(plan: ecs)).last).to include("desired_count: 2")
    end

    it "caps a long answer at a line boundary" do
      small = described_class.new(config: config, max_bytes: 200, clock: -> { now }).build
      stubs["ec2"].stub_responses(:describe_volumes, volumes: (1..20).map { |i| { volume_id: "vol-#{i}", size: i } })
      request = { jsonrpc: "2.0", id: 1, method: "tools/call",
                  params: { name: "call", arguments: pins("call", open).merge("service" => "ec2",
                                                                              "operation" => "DescribeVolumes") } }
      text = JSON.parse(small.handle_json(request.to_json, auth_info: context(plan: open))).dig("result", "content", 0,
                                                                                                "text")
      expect(text).to include("[truncated:")
      expect(text.lines[-2]).to end_with("\n")
    end
  end
end
