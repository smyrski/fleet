# typed: strict
# frozen_string_literal: true

require "uri"
require "aws-sigv4"
require "ruby_llm"
require "fleet/aws_credentials"
require "fleet/brain/prompt_layout"

module Fleet
  module Brain
    module Providers
      # RubyLLM's Bedrock Converse provider with the three things Fleet's cached layout
      # needs (design §11.2). The class keeps the name `Bedrock`, so RubyLLM's slug, config
      # and registry lookups are unchanged; ModelRouter uses it for `bedrock/...` models.
      #
      # - A tools checkpoint. RubyLLM merges a tool's provider params into its `toolSpec`,
      #   but Converse takes `cachePoint` as its own entry in `toolConfig.tools`. It is
      #   appended after the last tool when that declaration asks for it.
      # - One message per role turn. Converse rejects consecutive messages with the same
      #   role, and RubyLLM renders the trailing context message, and a transcript cache
      #   checkpoint, as user messages of their own. Consecutive messages with the same
      #   role are folded into one, blocks in order, so a `cachePoint` lands right after
      #   the content it closes (tool results included).
      # - Uncached input tokens. Converse reports `inputTokens` without the cache reads and
      #   writes, which RubyLLM 1.16 subtracts again. The uncached count is derived from
      #   `totalTokens`, which holds under either reading of `inputTokens`, for a
      #   ConverseStream `metadata` event as for a Converse response.
      #
      # It also signs with Fleet's AWS credential chain (AwsCredentials) when the worker set
      # one. RubyLLM signs with the static keys in its config and has no credentials hook, so
      # `sign_headers` is replaced by aws-sigv4 reading the Source on every request, which
      # keeps IRSA credentials fresh. Without a Source, RubyLLM's own signing is used.
      class Bedrock < RubyLLM::Providers::Bedrock
        extend T::Sig

        SERVICE = "bedrock"

        class << self
          extend T::Sig

          # Set once at worker boot (Brain::Worker.configure_llm), read by every request.
          sig { returns(T.nilable(AwsCredentials::Source)) }
          attr_accessor :credential_source

          # With a credential source only the region is needed: there are no keys in config.
          sig { returns(T::Array[Symbol]) }
          def configuration_requirements
            credential_source ? %i[bedrock_region] : super
          end
        end

        private

        sig do
          params(method: String, path: String, body: String, base_url: String).returns(T::Hash[String, String])
        end
        def sign_headers(method, path, body, base_url: api_base)
          source = self.class.credential_source
          return super if source.nil?

          signer = Aws::Sigv4::Signer.new(service: SERVICE, region: bedrock_region, credentials_provider: source)
          # Faraday resolves the request path against the API base the same way.
          signed = signer.sign_request(http_method: method, url: URI.join(base_url, path).to_s, body: body).headers
          { "X-Amz-Date" => signed["x-amz-date"], "X-Amz-Content-Sha256" => signed["x-amz-content-sha256"],
            "X-Amz-Security-Token" => signed["x-amz-security-token"], "Authorization" => signed["authorization"],
            "Content-Type" => "application/json" }.compact
        end

        sig do
          params(tools: T::Hash[Symbol, T.untyped], tool_prefs: T.untyped)
            .returns(T.nilable(T::Hash[Symbol, T.untyped]))
        end
        def render_tool_config(tools, tool_prefs)
          config = T.let(super, T.nilable(T::Hash[Symbol, T.untyped]))
          last = tools.values.last
          return config unless config && last.is_a?(ToolDeclaration) && last.cache_point?

          config.merge(tools: [*config[:tools], PromptLayout::CACHE_POINT])
        end

        sig { params(messages: T::Array[RubyLLM::Message]).returns(T::Array[T::Hash[Symbol, T.untyped]]) }
        def render_messages(messages)
          rendered = T.let(super, T::Array[T::Hash[Symbol, T.untyped]])
          rendered.each_with_object(T.let([], T::Array[T::Hash[Symbol, T.untyped]])) do |message, out|
            previous = out.last
            if previous && previous[:role] == message[:role]
              out[-1] = previous.merge(content: [*previous[:content], *message[:content]])
            else
              out << message
            end
          end
        end

        # ConverseStream's usage goes through RubyLLM's module function, not `input_tokens`
        # above, so the streaming path is pointed back at it.
        sig do
          params(metadata_usage: T::Hash[String, T.untyped], usage: T::Hash[String, T.untyped],
                 message_usage: T::Hash[String, T.untyped]).returns(T.nilable(Integer))
        end
        def extract_input_tokens(metadata_usage, usage, message_usage)
          converse = metadata_usage["inputTokens"] ? metadata_usage : usage
          return input_tokens(converse) if converse["inputTokens"]

          message_usage["input_tokens"]&.to_i
        end

        sig { params(usage: T::Hash[String, T.untyped]).returns(T.nilable(Integer)) }
        def input_tokens(usage)
          total = usage["totalTokens"]
          return usage["inputTokens"]&.to_i if total.nil?

          cached = usage["cacheReadInputTokens"].to_i + usage["cacheWriteInputTokens"].to_i
          [total.to_i - usage["outputTokens"].to_i - cached, 0].max
        end
      end
    end
  end
end
