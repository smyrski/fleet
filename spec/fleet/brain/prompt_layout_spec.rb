# typed: false
# frozen_string_literal: true

require "json"
require "fleet/brain"
require "fleet/testing/fake_llm"
require_relative "../../support/factories"

RSpec.describe Fleet::Brain::PromptLayout do
  let(:markers) { described_class::Markers }
  let(:cc) { { cache_control: { type: "ephemeral" } } }
  let(:point) { { cachePoint: { type: "default" } } }
  let(:call) { Fleet::Contracts::ToolCall.new(id: "c1", name: "loki__query", arguments: { "q" => "x" }) }
  let(:transcript) do
    [row(0, "system", "You are helpful."), row(1, "user", "Investigate."),
     row(2, "assistant", "Looking.", tool_calls: [call]), row(3, "tool", "", tool_call_id: "c1"),
     row(4, "assistant", "Done?"), row(5, "tool", "42", tool_call_id: "c2")]
  end

  define_method(:row) do |seq, role, content, tool_calls: [], tool_call_id: nil|
    Fleet::Registry::MessageRecord.new(id: "m#{seq}", run_id: "run_1", epoch: 0, seq: seq, role: role, content: content,
                                       tool_calls: tool_calls, tool_call_id: tool_call_id, created_at: "t")
  end

  describe ".estimate_tokens" do
    it "sums the chars-over-four estimate of every row plus the tool definitions" do
      estimate = Fleet::Workflows::TokenEstimate
      rows = transcript.sum { |r| estimate.text(r.content) + estimate.calls(r.tool_calls) }
      schemas = [Factories.tool_schema]
      expect(described_class.estimate_tokens(transcript, tools: schemas)).to eq(rows + estimate.tools(schemas))
      expect(described_class.estimate_tokens(transcript)).to eq(rows)
    end
  end

  describe "#tools" do
    let(:schemas) { [Factories.tool_schema(name: "a"), Factories.tool_schema(name: "b")] }

    it "keeps catalog order and puts the cache_control breakpoint on the last tool" do
      tools = described_class.new(markers: markers::CacheControl).tools(schemas)
      expect(tools.keys).to eq(%i[a b])
      expect(tools[:a].provider_params).to eq({})
      expect(tools[:b].provider_params).to eq(cc)
      expect(tools.values.map(&:cache_point?)).to eq([false, false])
      expect(tools[:b].name).to eq("b")
      expect(tools[:b].description).to eq("Query logs")
      expect(tools[:b].params_schema).to eq({ "type" => "object", "properties" => {} })
      expect(tools[:b].parameters).to eq({})
    end

    it "asks for a Converse cachePoint after the last tool only where the model caches tools" do
      expect(described_class.new(markers: markers::CachePoint).tools(schemas).values.map(&:cache_point?))
        .to eq([false, true])
      [markers::CachePointNoTools, markers::None].each do |style|
        tools = described_class.new(markers: style).tools(schemas).values
        expect(tools.map(&:cache_point?)).to eq([false, false])
        expect(tools.map(&:provider_params)).to eq([{}, {}])
      end
    end
  end

  describe "#messages" do
    it "marks the system prompt, the previous request's end and the last row for cache_control" do
      messages = described_class.new(markers: markers::CacheControl).messages(transcript, trailer: "Run context")
      expect(messages.map(&:role)).to eq(%i[system user assistant tool assistant tool user])
      expect(messages[0].content.value).to eq([{ type: "text", text: "You are helpful." }.merge(cc)])
      expect(messages[1].content.value).to eq([{ type: "text", text: "Investigate." }])
      expect(messages[2].tool_calls["c1"].arguments).to eq({ "q" => "x" })
      expect(messages[3].content.value).to eq([{ type: "tool_result", tool_use_id: "c1",
                                                 content: [{ type: "text", text: "(no output)" }] }.merge(cc)])
      expect(messages[3].tool_call_id).to eq("c1")
      expect(messages[4].tool_calls).to be_nil
      expect(messages[5].content.value).to eq([{ type: "tool_result", tool_use_id: "c2",
                                                 content: [{ type: "text", text: "42" }] }.merge(cc)])
      expect(messages[6].content).to eq("Run context")
    end

    it "marks only the last row before any assistant turn, and never an assistant row" do
      first = described_class.new(markers: markers::CacheControl).messages(transcript.first(2), trailer: "ctx")
      expect(first[1].content.value).to eq([{ type: "text", text: "Investigate." }.merge(cc)])
      ending = described_class.new(markers: markers::CacheControl).messages(transcript.first(3), trailer: "ctx")
      expect(ending[1].content.value).to eq([{ type: "text", text: "Investigate." }.merge(cc)])
      expect(ending[2].content).to eq("Looking.")
      opening = described_class.new(markers: markers::CacheControl).messages([row(0, "assistant", "Hi.")], trailer: "c")
      expect(opening.map(&:content)).to eq(["Hi.", "c"])
    end

    it "follows the system prompt and each marked row with a Converse cachePoint" do
      messages = described_class.new(markers: markers::CachePointNoTools).messages(transcript, trailer: "ctx")
      expect(messages.map(&:role)).to eq(%i[system user assistant tool user assistant tool user user])
      expect(messages[0].content.value).to eq([{ text: "You are helpful." }, point])
      expect(messages[3].content).to eq("(no output)")
      expect(messages[4].content.value).to eq([point])
      expect(messages[6].content).to eq("42")
      expect(messages[7].content.value).to eq([point])
      expect(messages[8].content).to eq("ctx")
    end

    it "sends plain messages without a cache style" do
      messages = described_class.new.messages(transcript, trailer: "ctx")
      expect(messages.map(&:content)).to eq(["You are helpful.", "Investigate.", "Looking.", "(no output)", "Done?",
                                             "42", "ctx"])
    end
  end

  # Renders three consecutive turns of one run through the real RubyLLM providers and checks
  # that each request starts with everything the one before left in the cache, byte for byte.
  describe "prefix stability across turns" do
    let(:config) do
      RubyLLM::Configuration.new.tap do |c|
        c.anthropic_api_key = "k"
        c.openai_api_key = "k"
        c.bedrock_api_key = "k"
        c.bedrock_secret_key = "s"
        c.bedrock_region = "us-east-1"
      end
    end
    let(:schemas) do
      [Factories.tool_schema(name: "loki__query"), Factories.tool_schema(name: "scripts__echo"),
       Factories.tool_schema(name: "finish")]
    end
    let(:calls) do
      [Fleet::Contracts::ToolCall.new(id: "c2", name: "scripts__echo", arguments: { "text" => "a", "n" => 1 }),
       Fleet::Contracts::ToolCall.new(id: "c3", name: "loki__query", arguments: { "q" => "b" })]
    end
    let(:turns) do
      one = [row(0, "system", "Preamble.\n\nAgent instructions."), row(1, "user", "Task: look.")]
      two = one + [row(2, "assistant", "Checking.", tool_calls: [call]), row(3, "tool", "line 1\nline 2",
                                                                             tool_call_id: "c1")]
      three = two + [row(4, "assistant", "", tool_calls: calls), row(5, "tool", "A", tool_call_id: "c2"),
                     row(6, "tool", "", tool_call_id: "c3")]
      [one, two, three]
    end

    define_method(:prefixes) do |api, style, model|
      provider = { "anthropic" => RubyLLM::Providers::Anthropic, "openai" => RubyLLM::Providers::OpenAI,
                   "bedrock" => Fleet::Brain::Providers::Bedrock }.fetch(api).new(config)
      info = RubyLLM.models.find(model, api)
      turns.each_with_index.map do |rows, index|
        layout = described_class.new(markers: style)
        payload = provider.send(:render_payload, layout.messages(rows, trailer: "Run context: turn=#{index + 1}."),
                                tools: layout.tools(schemas), temperature: nil, model: info, tool_prefs: {})
        body = JSON.parse(JSON.generate(payload))
        body.delete("tools") if api == "bedrock" # RubyLLM's internal mirror of toolConfig.tools, never sent
        Fleet::Testing::FakeLLM::CachePrefix.new(Fleet::Testing::FakeLLM::RequestView.new(api, body))
      end
    end

    define_method(:expect_stable) do |prefixes|
      prefixes.each_cons(2) do |previous, current|
        expect(current.extends?(previous)).to be(true)
        expect(current.cached_length).to be > previous.cached_length
      end
    end

    it "keeps Anthropic's prefix stable with four cache_control breakpoints" do
      prefixes = prefixes("anthropic", markers::CacheControl, "claude-haiku-4-5")
      expect_stable(prefixes)
      expect(prefixes.map(&:markers)).to eq([3, 4, 4])
      # tools, system, then every transcript block before the trailer
      expect(prefixes.map(&:cached_length)).to eq([5, 8, 12])
    end

    it "keeps Bedrock Claude's prefix stable with four cachePoints" do
      prefixes = prefixes("bedrock", markers::CachePoint, "anthropic.claude-haiku-4-5-20251001-v1:0")
      expect_stable(prefixes)
      expect(prefixes.map(&:markers)).to eq([3, 4, 4])
      expect(prefixes.map(&:cached_length)).to eq([5, 8, 12])
    end

    it "keeps Bedrock Nova's prefix stable without a tools checkpoint" do
      prefixes = prefixes("bedrock", markers::CachePointNoTools, "amazon.nova-pro-v1:0")
      expect_stable(prefixes)
      expect(prefixes.map(&:markers)).to eq([2, 3, 3])
    end

    it "keeps OpenAI's prefix byte-identical up to the trailing context message" do
      prefixes = prefixes("openai", markers::None, "gpt-5")
      expect_stable(prefixes)
      expect(prefixes.map(&:markers)).to eq([0, 0, 0])
      # three tools, then the system and trigger messages, the assistant turn and its results
      expect(prefixes.map(&:cached_length)).to eq([5, 7, 10])
    end
  end
end
