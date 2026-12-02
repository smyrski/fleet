# typed: false
# frozen_string_literal: true

require "fleet"
require "support/factories"

RSpec.describe Fleet::MCP::Pagerduty::Scope do
  define_method(:context_for) do |tools|
    plan = Factories.run_plan(tools: tools)
    Fleet::MCP::RunContext.new(run_id: "run_1", server: "pagerduty", plan: plan,
                               call: Fleet::MCP::RunContext::CallInfo.new, store: Fleet::Registry::MemoryStore.new,
                               credentials: nil)
  end
  define_method(:tool) do |name, properties: {}, pinned: {}, server: "pagerduty"|
    Factories.tool_schema(name: "#{server}__#{name}", server: server, pinned_arguments: pinned,
                          input_schema: { "type" => "object", "properties" => properties })
  end

  it "unions the pins of every tool of the server: a scalar pin and a list's enum" do
    scope = described_class.from(context_for(
                                   [tool("incidents", properties: { "service_id" => { "enum" => %w[PA PB] } }),
                                    tool("incident", pinned: { "service_id" => "PC", "escalation_policy_id" => "E1" }),
                                    tool("oncall", properties: { "service_id" => true }),
                                    Factories.tool_schema(name: "pagerduty__services", server: "pagerduty",
                                                          input_schema: { "type" => "object" }),
                                    tool("incidents", server: "other",
                                                      properties: { "service_id" => { "enum" => ["PX"] } })]
                                 ))
    expect([scope.services, scope.policies, scope.services_pinned?]).to eq([%w[PA PB PC], ["E1"], true])
  end

  it "is unpinned when no tool of the server pins anything" do
    scope = described_class.from(context_for([tool("incidents",
                                                   properties: { "service_id" => { "type" => "string" } })]))
    expect([scope.services, scope.policies, scope.services_pinned?]).to eq([nil, nil, false])
    expect(scope.service?("ANY")).to be(true)
    scope.service!("ANY")
    scope.incident!({ "id" => "Q1", "service" => { "id" => "ANY" } })
    scope.policy!("E9") { raise "not needed" }
  end

  it "refuses services, incidents and escalation policies outside the pins" do
    scope = described_class.new(services: %w[PA PB], policies: nil)
    expect(scope.service?("PA")).to be(true)
    expect { scope.service!("PZ") }
      .to raise_error(Fleet::MCP::RunContext::Refused,
                      "pagerduty: service PZ is not one this agent may use (pinned: PA, PB)")
    expect { scope.incident!({ "id" => "Q9", "service" => { "id" => "PZ" } }) }
      .to raise_error(Fleet::MCP::RunContext::Refused, /incident Q9 is on a service this agent may not use/)
    scope.policy!("E1") { ["E1"] } # the escalation policy of a pinned service
    expect { scope.policy!("E2") { ["E1"] } }
      .to raise_error(Fleet::MCP::RunContext::Refused, "pagerduty: escalation policy E2 is not one this agent may use")

    pinned = described_class.new(policies: ["E1"])
    pinned.policy!("E1") { raise "not needed" }
    expect { pinned.policy!("E2") { ["E2"] } }.to raise_error(Fleet::MCP::RunContext::Refused)
  end
end
