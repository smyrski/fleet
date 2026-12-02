# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"

module Fleet
  module Testing
    module FakeLLM
      # The parts of a chat request that fixtures match on, read the same way from an
      # Anthropic Messages body, an OpenAI chat-completions body and a Bedrock Converse body.
      class RequestView
        extend T::Sig

        ANTHROPIC = "anthropic"
        OPENAI = "openai"
        BEDROCK = "bedrock"

        # The most recent tool result in the conversation and the tool that produced it.
        class ToolResult < T::Struct
          const :tool, T.nilable(String)
          const :content, String
        end

        sig { returns(String) }
        attr_reader :api

        sig { returns(T::Hash[String, T.untyped]) }
        attr_reader :body

        # Converse names the model in the URL path rather than the body.
        sig { params(api: String, body: T::Hash[String, T.untyped], model: T.nilable(String)).void }
        def initialize(api, body, model = nil)
          @api = api
          @body = body
          @model = model
        end

        sig { returns(T.nilable(String)) }
        def model
          return @model if @model

          value = @body["model"]
          value.is_a?(String) ? value : nil
        end

        sig { returns(T::Array[T::Hash[String, T.untyped]]) }
        def messages
          list = @body["messages"]
          list.is_a?(Array) ? list.grep(Hash) : []
        end

        # All conversation text, one message per line: the system prompt (Anthropic and
        # Converse `system`, or OpenAI system messages), every message's text parts, and
        # every tool result.
        sig { returns(String) }
        def text
          [text_of(@body["system"]), *messages.map { |m| text_of(m["content"]) }].reject(&:empty?).join("\n")
        end

        # Text of the final message: its text parts and, for Anthropic and Converse, its tool results.
        sig { returns(T.nilable(String)) }
        def last_message_text
          last = messages.last
          last.nil? ? nil : text_of(last["content"])
        end

        sig { returns(T.nilable(ToolResult)) }
        def last_tool_result
          names = tool_names_by_id
          results = @api == OPENAI ? openai_results(names) : block_results(names)
          results.last
        end

        # The content blocks of a message (Anthropic and Converse); string content is one text block.
        sig { params(message: T::Hash[String, T.untyped]).returns(T::Array[T::Hash[String, T.untyped]]) }
        def self.blocks(message)
          content = message["content"]
          return [{ "type" => "text", "text" => content }] if content.is_a?(String)

          content.is_a?(Array) ? content.grep(Hash) : []
        end

        private

        sig { params(content: T.untyped).returns(String) }
        def text_of(content)
          case content
          when String then content
          when Array then content.grep(Hash).filter_map { |block| block_text(block) }.join("\n")
          else ""
          end
        end

        # Anthropic blocks carry a `type`; Converse blocks are keyed by their kind.
        sig { params(block: T::Hash[String, T.untyped]).returns(T.nilable(String)) }
        def block_text(block)
          case block["type"]
          when "text" then block["text"].to_s
          when "tool_result" then text_of(block["content"])
          when nil
            return block["text"].to_s if block.key?("text")

            result = block["toolResult"]
            result.is_a?(Hash) ? text_of(result["content"]) : nil
          end
        end

        # tool_use id (Anthropic), toolUseId (Converse) or tool_call id (OpenAI) => tool name,
        # from assistant turns.
        sig { returns(T::Hash[String, String]) }
        def tool_names_by_id
          messages.each_with_object({}) do |message, names|
            if @api == OPENAI
              Array(message["tool_calls"]).grep(Hash).each do |call|
                names[call["id"].to_s] = call.dig("function", "name").to_s
              end
            else
              self.class.blocks(message).each do |b|
                names[b["id"].to_s] = b["name"].to_s if b["type"] == "tool_use"
                use = b["toolUse"]
                names[use["toolUseId"].to_s] = use["name"].to_s if use.is_a?(Hash)
              end
            end
          end
        end

        sig { params(names: T::Hash[String, String]).returns(T::Array[ToolResult]) }
        def block_results(names)
          messages.flat_map do |message|
            self.class.blocks(message).filter_map do |b|
              if b["type"] == "tool_result"
                ToolResult.new(tool: names[b["tool_use_id"].to_s], content: text_of(b["content"]))
              elsif (result = b["toolResult"]).is_a?(Hash)
                ToolResult.new(tool: names[result["toolUseId"].to_s], content: text_of(result["content"]))
              end
            end
          end
        end

        sig { params(names: T::Hash[String, String]).returns(T::Array[ToolResult]) }
        def openai_results(names)
          messages.select { |m| m["role"] == "tool" }.map do |m|
            ToolResult.new(tool: names[m["tool_call_id"].to_s], content: text_of(m["content"]))
          end
        end
      end
    end
  end
end
