# typed: false
# frozen_string_literal: true

require "fleet/testing/fake_llm"

RSpec.describe Fleet::Testing::FakeLLM::CachePrefix do
  let(:cc) { { "cache_control" => { "type" => "ephemeral" } } }
  let(:point) { { "cachePoint" => { "type" => "default" } } }

  define_method(:prefix) do |api, body|
    described_class.new(Fleet::Testing::FakeLLM::RequestView.new(api, body))
  end

  describe "Anthropic" do
    let(:first) do
      go = { "type" => "text", "text" => "go" }.merge(cc)
      prefix("anthropic", "tools" => [{ "name" => "a" }.merge(cc)], "system" => [{ "type" => "text", "text" => "s" }],
                          "messages" => [{ "role" => "user", "content" => [go] },
                                         { "role" => "user", "content" => "ctx 1" }])
    end

    it "reads tools, system and message blocks in order, up to the last cache_control" do
      expect(first.segments).to eq(['{"name":"a"}', '{"type":"text","text":"s"}',
                                    '{"role":"user","block":{"type":"text","text":"go"}}',
                                    '{"role":"user","block":{"type":"text","text":"ctx 1"}}'])
      expect([first.markers, first.cached_length]).to eq([2, 3])
      expect(first.cached).to eq(first.segments.first(3))
    end

    it "accepts a request that keeps the cached blocks with the markers moved on, and string content as text" do
      later = prefix("anthropic", "tools" => [{ "name" => "a" }], "system" => "s",
                                  "messages" => [{ "role" => "user", "content" => "go" },
                                                 { "role" => "assistant", "content" => "ok" }])
      expect(later.extends?(first)).to be(true)
      expect(later.markers).to eq(0)
    end

    it "rejects a request whose cached blocks changed" do
      changed = prefix("anthropic", "tools" => [{ "name" => "a" }], "system" => "s2", "messages" => [])
      expect(changed.extends?(first)).to be(false)
      expect(prefix("anthropic", {}).segments).to eq([])
    end
  end

  describe "Bedrock Converse" do
    it "treats cachePoint entries as markers that cover everything before them" do
      body = { "toolConfig" => { "tools" => [{ "toolSpec" => { "name" => "a" } }, point] },
               "system" => [{ "text" => "s" }, point],
               "messages" => [{ "role" => "user", "content" => [{ "text" => "go" }, point, { "text" => "ctx" }] }] }
      converse = prefix("bedrock", body)
      expect(converse.segments).to eq(['{"toolSpec":{"name":"a"}}', '{"text":"s"}',
                                       '{"role":"user","block":{"text":"go"}}',
                                       '{"role":"user","block":{"text":"ctx"}}'])
      expect([converse.markers, converse.cached_length]).to eq([3, 3])
      expect(prefix("bedrock", "toolConfig" => "x").segments).to eq([])
    end
  end

  describe "OpenAI-compatible" do
    it "caches everything before the trailing message, with no markers" do
      openai = prefix("openai", "tools" => [{ "function" => { "name" => "a" } }],
                                "messages" => [{ "role" => "system", "content" => "s" },
                                               { "role" => "user", "content" => "ctx" }])
      expect(openai.segments.size).to eq(3)
      expect([openai.markers, openai.cached_length]).to eq([0, 2])
      expect(prefix("openai", {}).cached_length).to eq(0)
    end
  end
end
