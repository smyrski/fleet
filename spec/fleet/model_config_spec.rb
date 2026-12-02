# typed: false
# frozen_string_literal: true

require "tmpdir"
require "fleet/model_config"

RSpec.describe Fleet::ModelConfig do
  let(:triton) do
    { "kind" => "openai_compatible", "base_url" => "http://triton:9000/v1", "prompt_cache" => "automatic",
      "api_key_env" => "TRITON_KEY",
      "models" => { "llama" => { "context_window" => 131_072, "max_output_tokens" => 8_192, "tools" => true },
                    "base" => { "context_window" => 8_192, "max_output_tokens" => 1_024, "tools" => false } } }
  end
  let(:data) do
    { "aliases" => { "default-smart" => %w[anthropic/claude-sonnet-5-5 default-cheap],
                     "default-cheap" => ["triton/llama"] },
      "providers" => { "anthropic" => { "kind" => "native", "prompt_cache" => "breakpoints" },
                       "openai" => { "kind" => "native" }, "triton" => triton },
      "prices" => { "triton/llama" => { "input" => 150_000, "output" => 300_000 } } }
  end
  let(:config) { described_class.from_hash(data) }

  define_method(:error_for) do |mutate|
    copy = Marshal.load(Marshal.dump(data))
    mutate.call(copy)
    described_class.from_hash(copy)
  rescue described_class::Error => e
    e.message
  end

  describe ".default" do
    it "loads the platform file, with aliases that carry cross-provider fallbacks and a Triton endpoint" do
      models = described_class.default(env: {})
      expect(models.expand("default-smart")).to eq(%w[anthropic/claude-sonnet-5-5 openai/gpt-5])
      expect(models.expand("default-cheap")).to include("triton/llama-3-3-70b-instruct")
      expect(models.provider("triton")).to have_attributes(openai_compatible?: true, prompt_cache: "automatic")
      expect(models.provider("anthropic").prompt_cache).to eq("breakpoints")
      expect(models.rates("triton", "llama-3-3-70b-instruct").input).to eq(150_000)
    end

    it "loads the file FLEET_MODEL_CONFIG points at" do
      Dir.mktmpdir do |dir|
        path = File.join(dir, "models.yaml")
        File.write(path, "aliases:\n  default-smart: [openai/gpt-5]\nproviders:\n  openai: { kind: native }\n")
        expect(described_class.default(env: { "FLEET_MODEL_CONFIG" => path }).expand("default-smart"))
          .to eq(["openai/gpt-5"])
      end
    end

    it "reports a missing or malformed file" do
      expect { described_class.load("/nonexistent/models.yaml") }.to raise_error(described_class::Error, /nonexistent/)
      Dir.mktmpdir do |dir|
        path = File.join(dir, "bad.yaml")
        File.write(path, "aliases: [\n")
        expect { described_class.load(path) }.to raise_error(described_class::Error, /bad\.yaml/)
      end
    end
  end

  describe ".from_hash" do
    it "parses providers, self-hosted models and prices, deriving missing cache rates" do
      expect(config.provider("triton").models["llama"].context_window).to eq(131_072)
      expect(config.provider("triton").api_key_env).to eq("TRITON_KEY")
      expect(config.provider("openai").prompt_cache).to eq("none")
      expect(config.rates("triton", "llama").serialize)
        .to eq({ "input" => 150_000, "output" => 300_000, "cached_input" => 15_000, "cache_creation" => 187_500 })
      expect(config.rates("openai", "gpt-5")).to be_nil
      expect(described_class.from_hash({}).aliases).to eq({})
    end

    it "rejects malformed sections with the path of the offending entry" do
      expect(error_for(->(d) { d.replace({ "aliases" => [] }) })).to include("aliases must be of type Hash")
      expect(error_for(->(d) { d["aliases"]["x"] = [] })).to match(/aliases.x is empty/)
      expect(error_for(->(d) { d["aliases"]["x"] = "openai/gpt-5" })).to match(/aliases.x must be of type Array/)
      expect(error_for(->(d) { d["providers"]["openai"] = "native" })).to match(/providers.openai must be/)
      expect(error_for(->(d) { d["providers"]["openai"]["kind"] = "grpc" })).to include("kind must be one of")
      expect(error_for(->(d) { d["providers"]["openai"]["prompt_cache"] = "on" })).to include("prompt_cache must")
      expect(error_for(->(d) { d["providers"]["openai"]["stream"] = "yes" })).to include("stream must be true or")
      expect(error_for(->(d) { d["providers"]["triton"].delete("base_url") })).to include("base_url must be")
      expect(error_for(lambda { |d|
        d["providers"]["openai"]["base_url"] = "http://x"
      })).to include("only openai_compatible")
      expect(error_for(->(d) { d["providers"]["triton"]["models"]["llama"]["tools"] = "yes" }))
        .to include("tools must be true or false")
      expect(error_for(->(d) { d["providers"]["triton"]["models"]["llama"].delete("context_window") }))
        .to include("context_window must be of type Integer")
      expect(error_for(lambda { |d|
        d["prices"]["triton/llama"]["input"] = 0.15
      })).to include("input must be of type Integer")
      expect(error_for(->(d) { d["prices"]["triton/llama"]["output"] = -1 })).to include("must not be negative")
      expect(error_for(->(d) { d["prices"]["triton/llama"].delete("output") })).to include("output must be of type")
      expect(error_for(->(d) { d["prices"]["triton/llama"]["egress"] = 1 })).to include("unknown rate egress")
    end

    it "rejects alias entries that name unconfigured providers and alias cycles" do
      expect(error_for(->(d) { d["aliases"]["x"] = ["acme/thing"] })).to include('"acme/thing" is not an alias')
      expect(error_for(->(d) { d["aliases"]["x"] = ["openai/"] })).to include('"openai/" is not an alias')
      expect(error_for(->(d) { d["aliases"]["default-cheap"] = ["default-smart"] }))
        .to include("alias cycle: default-smart -> default-cheap -> default-smart")
    end
  end

  describe "#expand and #supports_tools?" do
    it "expands aliases recursively and passes other names through" do
      expect(config.expand("default-smart")).to eq(%w[anthropic/claude-sonnet-5-5 triton/llama])
      expect(config.expand("openai/gpt-5")).to eq(["openai/gpt-5"])
    end

    it "requires every model an alias reaches to call tools" do
      expect(config.supports_tools?("default-smart")).to be(true)
      expect(config.supports_tools?("triton/base")).to be(false)
      expect(config.supports_tools?("triton/missing")).to be(false)
      expect(config.supports_tools?("openai/text-embedding-3-small")).to be(false)
      expect(config.supports_tools?("openai")).to be(false)
      expect(config.supports_tools?("")).to be(false)
      mixed = described_class.from_hash(data.merge("aliases" => { "mix" => %w[openai/gpt-5 triton/base] }))
      expect(mixed.supports_tools?("mix")).to be(false)
    end
  end
end
