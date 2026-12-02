# typed: false
# frozen_string_literal: true

require "yaml"
require "fleet"
require "support/factories"
# Specs name these SDK classes directly; the service itself requires each gem on first use.
require "aws-sdk-autoscaling"
require "aws-sdk-cloudwatch"
require "aws-sdk-ec2"
require "aws-sdk-ecs"

# Builds what the aws tool service sees behind its mount, for specs: a plan whose tools are
# the catalog entry's (with the given pins, enum constraints and approvals), and leases of
# `aws-ro` / `aws-rw` holding fake STS keys. AWS itself is the SDK's stubbed clients
# (`stub_responses: true`), one per service, handed out by AwsService::Stubs.
module AwsService
  CATALOG = YAML.safe_load_file(File.expand_path("../../lib/fleet/controller/catalog/aws.yaml", __dir__))
  ACCOUNT = "111122223333"

  # rubocop:disable Metrics/ParameterLists -- one keyword per plan variation the specs need
  def self.plan(pins: { "region" => "us-east-1" }, enums: {}, allow: nil, resources: nil, gated: true, approved: nil,
                region: nil)
    # rubocop:enable Metrics/ParameterLists
    c = Fleet::Contracts
    tools = CATALOG.dig("spec", "tools").map do |name, tool|
      schema = JSON.parse(JSON.generate(tool["input_schema"]))
      enums.each { |param, values| (schema["properties"][param] ||= { "type" => "string" })["enum"] = values }
      pinned = pins.dup
      pinned["allow"] = allow if allow && name == "call"
      pinned["resources"] = resources if resources
      needs = approved.nil? ? tool["risk"] != "read" : approved.include?(name)
      Factories.tool_schema(name: "aws__#{name}", server: "aws", risk: tool["risk"], requires_approval: needs,
                            pinned_arguments: pinned, input_schema: schema)
    end
    Factories.run_plan(
      tools: tools,
      credentials: [c::CredentialSpec.new(name: "aws-ro", engine: "aws", role: "ro", region: region),
                    c::CredentialSpec.new(name: "aws-rw", engine: "aws", role: "rw", region: region,
                                          require_approval: gated)],
      mcp_servers: [c::McpServerSpec.new(name: "aws", transport: "streamable", service: true,
                                         credentials: ["aws-ro"], write_credentials: ["aws-rw"])]
    )
  end

  def self.lease(spec, fields: {})
    keys = { "access_key_id" => "ASIA#{spec.name.upcase.delete('-')}", "secret_access_key" => "secret-#{spec.name}",
             "session_token" => "session-#{spec.name}" }
    keys["region"] = spec.region if spec.region
    Fleet::MCP::Lease.new(name: spec.name, engine: "aws", fields: keys.merge(fields))
  end

  # One stubbed client per service, made on first use with the options the server asked for;
  # `built` records every [service, options] the server connected with.
  class Stubs
    attr_reader :built

    def initialize
      @clients = {}
      @built = []
    end

    def [](service)
      @clients[service] ||= Fleet::MCP::Aws::Services.client_class(service)
                                                     .new(region: "us-east-1", stub_responses: true)
    end

    def connect
      lambda do |service, options|
        @built << [service, options]
        self[service]
      end
    end

    def identity(account: ACCOUNT)
      self["sts"].stub_responses(:get_caller_identity, account: account, user_id: "AROA:fleet",
                                                       arn: "arn:aws:sts::#{account}:assumed-role/fleet/run")
    end

    # The params of every request a stubbed client received for `operation`.
    def requests(service, operation)
      self[service].api_requests.select { |r| r[:operation_name] == operation }.map { |r| r[:params] }
    end
  end
end
