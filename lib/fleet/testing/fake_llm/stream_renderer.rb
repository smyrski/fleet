# typed: strict
# frozen_string_literal: true

require "json"
require "sorbet-runtime"
require "fleet/testing/fake_llm/script"
require "fleet/testing/fake_llm/request_view"
require "fleet/testing/fake_llm/renderer"
require "fleet/testing/fake_llm/event_stream"

module Fleet
  module Testing
    module FakeLLM
      # A streamed reply, ready to write: its frames in order and where it pauses.
      # `pause_at` is how many frames go out before the stream waits for `options.pause_gate`.
      class Stream < T::Struct
        const :content_type, String
        const :frames, T::Array[String]
        const :pause_at, T.nilable(Integer), default: nil
        const :options, StreamOptions, default: StreamOptions.new
      end

      # Renders a scripted Response as the event stream each provider sends for a streamed
      # request: Anthropic and OpenAI server-sent events, Bedrock ConverseStream AWS
      # event-stream messages. Text and JSON tool arguments are split into pieces of
      # `stream.chunk_chars` characters. The usage matches Renderer's non-streamed bodies.
      module StreamRenderer
        extend T::Sig

        SSE = "text/event-stream; charset=utf-8"
        EVENT_STREAM = "application/vnd.amazon.eventstream"

        Body = T.type_alias { T::Hash[String, T.untyped] }

        # Collects frames and marks the pause point.
        class Frames
          extend T::Sig

          sig { void }
          def initialize
            @frames = T.let([], T::Array[String])
            @pause_at = T.let(nil, T.nilable(Integer))
          end

          sig { params(frame: String).void }
          def <<(frame)
            @frames << frame
          end

          sig { void }
          def pause!
            @pause_at = @frames.size
          end

          # Adds one frame per text piece (from the block), pausing after `before_pause` of them.
          sig do
            params(pieces: T::Array[String], before_pause: T.nilable(Integer),
                   blk: T.proc.params(piece: String).returns(String)).void
          end
          def text(pieces, before_pause, &blk)
            pause! if before_pause&.zero?
            pieces.each_with_index do |piece, i|
              self << blk.call(piece)
              pause! if before_pause == i + 1
            end
          end

          sig { params(content_type: String, options: StreamOptions).returns(Stream) }
          def to_stream(content_type, options)
            Stream.new(content_type: content_type, frames: @frames, pause_at: @pause_at, options: options)
          end
        end

        sig { params(view: RequestView, response: Response, seq: Integer).returns(Stream) }
        def self.render(view, response, seq:)
          case view.api
          when RequestView::ANTHROPIC then anthropic(response, view.model, seq)
          when RequestView::BEDROCK then converse(response, seq)
          else openai(response, view.model, seq, include_usage: include_usage?(view.body))
          end
        end

        # Text pieces, and how many of them go out before the pause (nil without one). A pause
        # beyond the end of the text comes after all of it.
        sig { params(text: String, options: StreamOptions).returns([T::Array[String], T.nilable(Integer)]) }
        def self.text_pieces(text, options)
          size = options.chunk_chars
          pause = options.pause_after_chars
          return [split(text, size), nil] if pause.nil?

          head = split(text[0, pause].to_s, size)
          [head + split(text[pause..].to_s, size), head.size]
        end

        sig { params(text: String, size: Integer).returns(T::Array[String]) }
        def self.split(text, size)
          text.each_char.each_slice(size).map(&:join)
        end

        sig { params(response: Response).returns(T::Boolean) }
        def self.text_block?(response)
          !(response.text.empty? && response.tool_calls.any?)
        end

        # message_start, ping, a content block per text and tool call, message_delta, message_stop.
        sig { params(response: Response, model: T.nilable(String), seq: Integer).returns(Stream) }
        def self.anthropic(response, model, seq)
          out = Frames.new
          out << sse("message_start", { "message" => anthropic_message(response.usage, model, seq) })
          out << sse("ping", {})
          text_block = text_block?(response)
          out << sse("content_block_start", { "index" => 0, "content_block" => { "type" => "text", "text" => "" } }) if
            text_block
          out.text(*text_pieces(response.text, response.stream)) do |piece|
            sse("content_block_delta", { "index" => 0, "delta" => { "type" => "text_delta", "text" => piece } })
          end
          out << sse("content_block_stop", { "index" => 0 }) if text_block
          each_tool(response, text_block) do |call, i, index, pieces|
            anthropic_tool(out, index, { "type" => "tool_use", "id" => call.id || "toolu_fake_#{seq}_#{i}",
                                         "name" => call.name, "input" => {} }, pieces)
          end
          anthropic_stop(out, response)
          out.to_stream(SSE, response.stream)
        end

        sig { params(out: Frames, response: Response).void }
        def self.anthropic_stop(out, response)
          out << sse("message_delta", { "delta" => { "stop_reason" => stop_reason(response, "tool_use", "end_turn"),
                                                     "stop_sequence" => nil },
                                        "usage" => { "output_tokens" => response.usage.output_tokens } })
          out << sse("message_stop", {})
        end

        # The message_start message: input and cache usage up front, one output token so far.
        sig { params(usage: Usage, model: T.nilable(String), seq: Integer).returns(Body) }
        def self.anthropic_message(usage, model, seq)
          { "id" => "msg_fake_#{seq}", "type" => "message", "role" => "assistant", "model" => model.to_s,
            "content" => [], "stop_reason" => nil, "stop_sequence" => nil,
            "usage" => { "input_tokens" => usage.input_tokens,
                         "cache_creation_input_tokens" => usage.cache_creation_tokens,
                         "cache_read_input_tokens" => usage.cache_read_tokens, "output_tokens" => 1 } }
        end

        sig { params(out: Frames, index: Integer, block: Body, pieces: T::Array[String]).void }
        def self.anthropic_tool(out, index, block, pieces)
          out << sse("content_block_start", { "index" => index, "content_block" => block })
          pieces.each do |piece|
            out << sse("content_block_delta",
                       { "index" => index, "delta" => { "type" => "input_json_delta", "partial_json" => piece } })
          end
          out << sse("content_block_stop", { "index" => index })
        end

        # A role chunk, content and tool_calls deltas, a finish_reason chunk, the usage chunk
        # when `stream_options.include_usage` asks for it, then [DONE].
        sig do
          params(response: Response, model: T.nilable(String), seq: Integer, include_usage: T::Boolean)
            .returns(Stream)
        end
        def self.openai(response, model, seq, include_usage:)
          out = Frames.new
          base = { "id" => "chatcmpl-fake-#{seq}", "object" => "chat.completion.chunk", "created" => 0,
                   "model" => model.to_s }
          out << openai_chunk(base, { "role" => "assistant", "content" => "" })
          out.text(*text_pieces(response.text, response.stream)) { |piece| openai_chunk(base, { "content" => piece }) }
          each_tool(response, false) do |call, i, _index, pieces|
            function = { "name" => call.name, "arguments" => "" }
            out << openai_chunk(base, { "tool_calls" => [{ "index" => i, "id" => call.id || "call_fake_#{seq}_#{i}",
                                                           "type" => "function", "function" => function }] })
            pieces.each do |piece|
              out << openai_chunk(base, { "tool_calls" => [{ "index" => i, "function" => { "arguments" => piece } }] })
            end
          end
          out << openai_chunk(base, {}, stop_reason(response, "tool_calls", "stop"))
          out << data(base.merge("choices" => [], "usage" => Renderer.openai_usage(response.usage))) if include_usage
          out << "data: [DONE]\n\n"
          out.to_stream(SSE, response.stream)
        end

        sig { params(base: Body, delta: Body, finish: T.nilable(String)).returns(String) }
        def self.openai_chunk(base, delta, finish = nil)
          data(base.merge("choices" => [{ "index" => 0, "delta" => delta, "finish_reason" => finish }]))
        end

        # messageStart, contentBlockDelta text pieces and contentBlockStop for the text,
        # contentBlockStart/Delta/Stop per tool call, messageStop, then metadata with usage.
        sig { params(response: Response, seq: Integer).returns(Stream) }
        def self.converse(response, seq)
          out = Frames.new
          out << EventStream.encode("messageStart", { "role" => "assistant" })
          text_block = text_block?(response)
          out.text(*text_pieces(response.text, response.stream)) do |piece|
            EventStream.encode("contentBlockDelta", { "contentBlockIndex" => 0, "delta" => { "text" => piece } })
          end
          out << EventStream.encode("contentBlockStop", { "contentBlockIndex" => 0 }) if text_block
          each_tool(response, text_block) do |call, i, index, pieces|
            converse_tool(out, index, { "toolUseId" => call.id || "tooluse_fake_#{seq}_#{i}", "name" => call.name },
                          pieces)
          end
          out << EventStream.encode("messageStop", { "stopReason" => stop_reason(response, "tool_use", "end_turn") })
          out << EventStream.encode("metadata", { "usage" => Renderer.converse_usage(response.usage),
                                                  "metrics" => { "latencyMs" => 0 } })
          out.to_stream(EVENT_STREAM, response.stream)
        end

        sig { params(out: Frames, index: Integer, tool_use: Body, pieces: T::Array[String]).void }
        def self.converse_tool(out, index, tool_use, pieces)
          out << EventStream.encode("contentBlockStart",
                                    { "contentBlockIndex" => index, "start" => { "toolUse" => tool_use } })
          pieces.each do |piece|
            out << EventStream.encode("contentBlockDelta", { "contentBlockIndex" => index,
                                                             "delta" => { "toolUse" => { "input" => piece } } })
          end
          out << EventStream.encode("contentBlockStop", { "contentBlockIndex" => index })
        end

        # Yields each tool call with its position, its content block index (after the text
        # block, if there is one) and its JSON arguments in pieces.
        sig do
          params(response: Response, after_text: T::Boolean,
                 blk: T.proc.params(call: ToolCall, i: Integer, index: Integer, pieces: T::Array[String]).void).void
        end
        def self.each_tool(response, after_text, &blk)
          response.tool_calls.each_with_index do |call, i|
            blk.call(call, i, after_text ? i + 1 : i, split(JSON.generate(call.arguments), response.stream.chunk_chars))
          end
        end

        sig { params(response: Response, tool_stop: String, done: String).returns(String) }
        def self.stop_reason(response, tool_stop, done)
          response.stop_reason || (response.tool_calls.any? ? tool_stop : done)
        end

        sig { params(body: T::Hash[String, T.untyped]).returns(T::Boolean) }
        def self.include_usage?(body)
          options = body["stream_options"]
          options.is_a?(Hash) && options["include_usage"] == true
        end

        sig { params(type: String, body: Body).returns(String) }
        def self.sse(type, body)
          "event: #{type}\ndata: #{JSON.generate({ 'type' => type }.merge(body))}\n\n"
        end

        sig { params(body: Body).returns(String) }
        def self.data(body)
          "data: #{JSON.generate(body)}\n\n"
        end
      end
    end
  end
end
