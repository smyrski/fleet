# typed: false
# frozen_string_literal: true

require "fleet/controller/config"

RSpec.describe Fleet::Controller::Config do
  describe ".model_supports_tools?" do
    it "accepts platform aliases and tool-capable provider models from the platform model config" do
      expect(described_class.model_supports_tools?("default-smart")).to be(true)
      expect(described_class.model_supports_tools?("default-cheap")).to be(true)
      expect(described_class.model_supports_tools?("anthropic/claude-sonnet-5-5")).to be(true)
      expect(described_class.model_supports_tools?("openai/gpt-5")).to be(true)
      expect(described_class.model_supports_tools?("triton/llama-3-3-70b-instruct")).to be(true)
    end

    it "rejects bare names, unknown providers, undeclared self-hosted models and non-chat models" do
      expect(described_class.model_supports_tools?("gpt-5")).to be(false)
      expect(described_class.model_supports_tools?("acme/thing")).to be(false)
      expect(described_class.model_supports_tools?("triton/unknown")).to be(false)
      expect(described_class.model_supports_tools?("openai/text-embedding-3-large")).to be(false)
    end

    it "reads whichever model config it is given" do
      models = Fleet::ModelConfig.from_hash(
        { "aliases" => { "default-smart" => ["local/base"] },
          "providers" => { "local" => { "kind" => "openai_compatible", "base_url" => "http://x/v1",
                                        "models" => { "base" => { "context_window" => 8192,
                                                                  "max_output_tokens" => 1024,
                                                                  "tools" => false } } } } }
      )
      expect(described_class.model_supports_tools?("default-smart", models: models)).to be(false)
    end
  end
end
