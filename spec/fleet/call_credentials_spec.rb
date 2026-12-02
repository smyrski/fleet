# typed: false
# frozen_string_literal: true

require "fleet/call_credentials"
require "support/factories"

RSpec.describe Fleet::CallCredentials do
  let(:plan) do
    Factories.run_plan(
      tools: [Factories.tool_schema(name: "shell", source: "shell"),
              Factories.tool_schema(name: "k8s__get", source: "mcp", server: "k8s", risk: "read"),
              Factories.tool_schema(name: "k8s__rollout_undo", source: "mcp", server: "k8s", risk: "write"),
              Factories.tool_schema(name: "k8s__delete_pod", source: "mcp", server: "k8s", risk: "destructive"),
              Factories.tool_schema(name: "team__deploy", source: "mcp", server: "team", risk: "write"),
              Factories.tool_schema(name: "loki__query", source: "mcp", server: "loki"),
              Factories.tool_schema(name: "scripts__echo", source: "scripts")],
      mcp_servers: [Fleet::Contracts::McpServerSpec.new(name: "k8s", transport: "streamable", service: true,
                                                        credentials: ["k8s-ro"], write_credentials: ["k8s-rw"]),
                    Fleet::Contracts::McpServerSpec.new(name: "team", transport: "streamable",
                                                        credentials: %w[team-a team-b])]
    )
  end

  define_method(:call) { |name, arguments = {}| Fleet::Contracts::ToolCall.new(id: "c1", name: name, arguments: arguments) }

  describe ".segments" do
    it "splits a command line into pipeline segments, quoting intact" do
      expect(described_class.segments("jq '.a | .b' x | grep -c y && sort; uniq")).to eq(
        ["jq '.a | .b' x", "grep -c y", "sort", "uniq"]
      )
      expect(described_class.segments("")).to eq([])
    end
  end

  describe ".for_call and .label" do
    it "names a tool service's read binding for read tools and its write binding for the others" do
      expect(described_class.for_call(plan, call("k8s__get"))).to eq(["k8s-ro"])
      expect(described_class.label(plan, call("k8s__rollout_undo"))).to eq("k8s-rw")
      expect(described_class.label(plan, call("k8s__delete_pod"))).to eq("k8s-rw")
    end

    it "names every credential of a server without a write binding, and none for other tools" do
      expect(described_class.label(plan, call("team__deploy"))).to eq("team-a, team-b")
      expect(described_class.label(plan, call("loki__query"))).to be_nil
      expect(described_class.label(plan, call("scripts__echo"))).to be_nil
      expect(described_class.label(plan, call("shell", { "command" => "jq ." }))).to be_nil
      expect(described_class.label(plan, call("nope"))).to be_nil
    end
  end
end
