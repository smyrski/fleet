# typed: strict
# frozen_string_literal: true

require "json"
require "sorbet-runtime"
require "fleet/testing/fake_llm/script"
require "fleet/testing/fake_llm/request_view"

module Fleet
  module Testing
    module FakeLLM
      # Renders a scripted Response as an Anthropic Messages, OpenAI chat-completions or
      # Bedrock Converse body, including tool calls and usage with cache-read and
      # cache-write token counts.
      module Renderer
        extend T::Sig

        Body = T.type_alias { T::Hash[String, T.untyped] }

        # `seq` numbers the request; it makes message and tool-call ids unique per server.
        sig { params(api: String, response: Response, model: T.nilable(String), seq: Integer).returns(Body) }
        def self.success(api, response, model:, seq:)
          case api
          when RequestView::ANTHROPIC then anthropic(response, model, seq)
          when RequestView::BEDROCK then converse(response, seq)
          else openai(response, model, seq)
          end
        end

        sig { params(api: String, type: String, message: String).returns(Body) }
        def self.error(api, type:, message:)
          case api
          when RequestView::ANTHROPIC then { "type" => "error", "error" => { "type" => type, "message" => message } }
          when RequestView::BEDROCK then { "message" => message, "__type" => type }
          else { "error" => { "message" => message, "type" => type, "code" => nil } }
          end
        end

        sig { params(response: Response, seq: Integer).returns(Body) }
        def self.converse(response, seq)
          content = T.let([], T::Array[Body])
          content << { "text" => response.text } unless response.text.empty? && response.tool_calls.any?
          response.tool_calls.each_with_index do |call, i|
            content << { "toolUse" => { "toolUseId" => call.id || "tooluse_fake_#{seq}_#{i}", "name" => call.name,
                                        "input" => call.arguments } }
          end
          { "output" => { "message" => { "role" => "assistant", "content" => content } },
            "stopReason" => response.stop_reason || (response.tool_calls.any? ? "tool_use" : "end_turn"),
            "usage" => converse_usage(response.usage), "metrics" => { "latencyMs" => 0 } }
        end

        # Converse reports `inputTokens` without the cache reads and writes, and a
        # `totalTokens` that adds them all up.
        sig { params(usage: Usage).returns(Body) }
        def self.converse_usage(usage)
          total = usage.input_tokens + usage.output_tokens + usage.cache_read_tokens + usage.cache_creation_tokens
          { "inputTokens" => usage.input_tokens, "outputTokens" => usage.output_tokens, "totalTokens" => total,
            "cacheReadInputTokens" => usage.cache_read_tokens, "cacheWriteInputTokens" => usage.cache_creation_tokens }
        end

        sig { params(models: T::Array[String], created_at: Integer).returns(Body) }
        def self.models(models, created_at:)
          data = models.map do |id|
            { "id" => id, "type" => "model", "object" => "model", "display_name" => id,
              "created_at" => Time.at(created_at).utc.strftime("%Y-%m-%dT%H:%M:%SZ"), "created" => created_at,
              "owned_by" => "fake-llm" }
          end
          { "data" => data, "object" => "list", "has_more" => false, "first_id" => models.first,
            "last_id" => models.last }
        end

        sig { params(response: Response, model: T.nilable(String), seq: Integer).returns(Body) }
        def self.anthropic(response, model, seq)
          content = T.let([], T::Array[Body])
          unless response.text.empty? && response.tool_calls.any?
            content << { "type" => "text",
                         "text" => response.text }
          end
          response.tool_calls.each_with_index do |call, i|
            content << { "type" => "tool_use", "id" => call.id || "toolu_fake_#{seq}_#{i}", "name" => call.name,
                         "input" => call.arguments }
          end
          usage = response.usage
          stop = response.stop_reason || (response.tool_calls.any? ? "tool_use" : "end_turn")
          { "id" => "msg_fake_#{seq}", "type" => "message", "role" => "assistant", "model" => model.to_s,
            "content" => content, "stop_reason" => stop,
            "stop_sequence" => nil,
            "usage" => { "input_tokens" => usage.input_tokens, "output_tokens" => usage.output_tokens,
                         "cache_read_input_tokens" => usage.cache_read_tokens,
                         "cache_creation_input_tokens" => usage.cache_creation_tokens } }
        end

        sig { params(response: Response, model: T.nilable(String), seq: Integer).returns(Body) }
        def self.openai(response, model, seq)
          message = T.let({ "role" => "assistant", "content" => response.text.empty? ? nil : response.text }, Body)
          if response.tool_calls.any?
            message["tool_calls"] = response.tool_calls.each_with_index.map do |call, i|
              { "id" => call.id || "call_fake_#{seq}_#{i}", "type" => "function",
                "function" => { "name" => call.name, "arguments" => JSON.generate(call.arguments) } }
            end
          end
          finish = response.stop_reason || (response.tool_calls.any? ? "tool_calls" : "stop")
          { "id" => "chatcmpl-fake-#{seq}", "object" => "chat.completion", "created" => 0, "model" => model.to_s,
            "choices" => [{ "index" => 0, "message" => message, "finish_reason" => finish }],
            "usage" => openai_usage(response.usage) }
        end

        # OpenAI counts cached input inside prompt_tokens; RubyLLM subtracts it back out.
        sig { params(usage: Usage).returns(Body) }
        def self.openai_usage(usage)
          prompt = usage.input_tokens + usage.cache_read_tokens + usage.cache_creation_tokens
          { "prompt_tokens" => prompt, "completion_tokens" => usage.output_tokens,
            "total_tokens" => prompt + usage.output_tokens,
            "prompt_tokens_details" => { "cached_tokens" => usage.cache_read_tokens,
                                         "cache_write_tokens" => usage.cache_creation_tokens } }
        end
      end
    end
  end
end
