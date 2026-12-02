# typed: false
# frozen_string_literal: true

require "fleet/agent_test"
require "support/agent_test_env"
require "support/factories"

RSpec.describe Fleet::AgentTest::FakeModel do
  let(:script) do
    Fleet::Testing::FakeLLM::Script.parse("name" => "spec", "responses" => [{ "text" => "hi", "repeat" => true }])
  end

  around do |example|
    WebMock.disable_net_connect!(allow_localhost: true)
    example.run
  ensure
    WebMock.disable_net_connect!
  end

  describe "a running fake reached over its control API" do
    subject(:remote) { described_class.remote("#{AgentTestEnv.model.url}/") }

    it "loads scripts and reads the request log" do
      remote.load(script)
      expect(remote.url).to eq(AgentTestEnv.model.url)
      expect(remote.requests).to eq([])
      remote.stop # nothing of ours to stop
    end

    it "reports a script the fake refuses" do
      bad = Fleet::Testing::FakeLLM::Script.new(responses: [Fleet::Testing::FakeLLM::Response.new(
        tool_calls: [Fleet::Testing::FakeLLM::ToolCall.new(name: "")]
      )])
      expect { remote.load(bad) }.to raise_error(described_class::Error, /refused the script: .*non-empty string/)
    end
  end

  describe "#route" do
    let(:spec) do
      Factories.model_spec(primary: "anthropic/claude-sonnet-5-5",
                           fallbacks: ["anthropic/claude-sonnet-4-5", "triton/llama-3-3-70b-instruct", "nope/x"])
    end
    let(:plan) { Factories.run_plan(model: spec) }

    it "points RubyLLM at the fake with stand-ins for models the registry lacks, then restores both" do
      before = RubyLLM.config.anthropic_api_base
      expect { RubyLLM.models.find("claude-sonnet-5-5", "anthropic") }.to raise_error(RubyLLM::ModelNotFoundError)
      seen = AgentTestEnv.model.route(plan) do |router|
        info = RubyLLM.models.find("claude-sonnet-5-5", "anthropic")
        [RubyLLM.config.anthropic_api_base, RubyLLM.config.openai_api_base, info.supports_functions?,
         router.candidates(spec).size]
      end
      url = AgentTestEnv.model.url
      expect(seen).to eq([url, "#{url}/v1", true, 4])
      expect(RubyLLM.config.anthropic_api_base).to eq(before)
      expect { RubyLLM.models.find("claude-sonnet-5-5", "anthropic") }.to raise_error(RubyLLM::ModelNotFoundError)
      expect(RubyLLM.models.all.count { |m| m.id == "claude-sonnet-4-5" && m.provider == "anthropic" }).to eq(1)
    end
  end
end
