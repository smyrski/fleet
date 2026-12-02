# typed: strict
# frozen_string_literal: true

require "json"
require "yaml"
require "sorbet-runtime"

module Fleet
  module Testing
    module FakeLLM
      # Raised for a fixture that does not follow the documented format (docs/e2e.md).
      class ScriptError < StandardError; end

      # Token counts the fake reports for one response. `input_tokens` is the uncached input;
      # cache reads and writes are reported separately, as the Anthropic API does.
      class Usage < T::Struct
        extend T::Sig

        const :input_tokens, Integer, default: 10
        const :output_tokens, Integer, default: 5
        const :cache_read_tokens, Integer, default: 0
        const :cache_creation_tokens, Integer, default: 0

        KEYS = %w[input_tokens output_tokens cache_read_tokens cache_creation_tokens].freeze

        sig { params(raw: T.untyped).returns(Usage) }
        def self.parse(raw)
          return new if raw.nil?

          hash = Script.object(raw, "usage")
          Script.unknown_keys!(hash, KEYS, "usage")
          values = hash.to_h { |key, value| [key.to_sym, Script.count(value, "usage.#{key}")] }
          new(**values)
        end
      end

      # One scripted tool call; `id` defaults to a generated, unique id.
      class ToolCall < T::Struct
        extend T::Sig

        const :name, String
        const :arguments, T::Hash[String, T.untyped], default: {}
        const :id, T.nilable(String), default: nil

        sig { params(raw: T.untyped).returns(ToolCall) }
        def self.parse(raw)
          hash = Script.object(raw, "tool_calls[]")
          Script.unknown_keys!(hash, %w[name arguments id], "tool_calls[]")
          name = hash["name"]
          raise ScriptError, "tool_calls[].name must be a non-empty string" unless name.is_a?(String) && !name.empty?

          arguments = Script.object(hash.fetch("arguments", {}), "tool_calls[].arguments")
          arguments.each_value { |value| Capture.parse(value) }
          new(name: name, arguments: arguments, id: Script.optional_string(hash["id"], "tool_calls[].id"))
        end

        # The call with every `{from_tool_result: ...}` argument filled from `text`, the most
        # recent tool result. Raises ScriptError when a pattern does not match.
        sig { params(text: T.nilable(String)).returns(ToolCall) }
        def resolve(text)
          resolved = arguments.transform_values do |value|
            capture = Capture.parse(value)
            capture.nil? ? value : capture.extract(text.to_s, name)
          end
          ToolCall.new(name: name, arguments: resolved, id: id)
        end
      end

      # An argument the fake copies from the latest tool result instead of a fixed value:
      # `{from_tool_result: "<regex with one capture group>", occurrence: <n, default 1>}`.
      # It lets a script answer with a value only the run knows, such as an OpenAPPA offer id.
      class Capture < T::Struct
        extend T::Sig

        const :pattern, Regexp
        const :occurrence, Integer, default: 1

        KEYS = %w[from_tool_result occurrence].freeze

        # nil for an ordinary argument value.
        sig { params(value: T.untyped).returns(T.nilable(Capture)) }
        def self.parse(value)
          return nil unless value.is_a?(Hash) && value.key?("from_tool_result")

          Script.unknown_keys!(value, KEYS, "tool_calls[].arguments")
          source = value["from_tool_result"]
          raise ScriptError, "from_tool_result must be a regular expression string" unless source.is_a?(String)

          occurrence = value.fetch("occurrence", 1)
          raise ScriptError, "occurrence must be a positive integer" unless occurrence.is_a?(Integer) && occurrence >= 1

          new(pattern: Regexp.new(source), occurrence: occurrence)
        rescue RegexpError => e
          raise ScriptError, "from_tool_result is not a regular expression: #{e.message}"
        end

        sig { params(text: String, tool: String).returns(String) }
        def extract(text, tool)
          found = text.scan(pattern)[occurrence - 1]
          value = found.is_a?(Array) ? found.first : found
          return value.to_s unless value.nil?

          raise ScriptError, "#{tool}: from_tool_result #{pattern.source.inspect} (occurrence #{occurrence}) " \
                             "matches nothing in the last tool result"
        end
      end

      # A scripted provider error: the HTTP status plus the error type and message bodies.
      class ErrorReply < T::Struct
        extend T::Sig

        const :status, Integer
        const :type, String, default: "api_error"
        const :message, String, default: "scripted error"

        sig { params(raw: T.untyped).returns(ErrorReply) }
        def self.parse(raw)
          hash = Script.object(raw, "error")
          Script.unknown_keys!(hash, %w[status type message], "error")
          status = hash["status"]
          unless status.is_a?(Integer) && status.between?(
            400, 599
          )
            raise ScriptError,
                  "error.status must be an HTTP status 400-599"
          end

          new(status: status, type: Script.optional_string(hash["type"], "error.type") || "api_error",
              message: Script.optional_string(hash["message"], "error.message") || "scripted error")
        end
      end

      # How a streamed reply is paced (docs/e2e.md). Text and JSON tool arguments go out in
      # pieces of `chunk_chars` characters, `delay_ms` apart. With `pause_after_chars` and
      # `pause_gate`, the stream stops once that many text characters are out and waits for
      # the gate; if it stays shut for the hold timeout, the connection is cut mid-stream.
      class StreamOptions < T::Struct
        extend T::Sig

        const :chunk_chars, Integer, default: 16
        const :delay_ms, Integer, default: 0
        const :pause_after_chars, T.nilable(Integer), default: nil
        const :pause_gate, T.nilable(String), default: nil

        KEYS = %w[chunk_chars delay_ms pause_after_chars pause_gate].freeze

        sig { params(raw: T.untyped).returns(StreamOptions) }
        def self.parse(raw)
          return new if raw.nil?

          hash = Script.object(raw, "stream")
          Script.unknown_keys!(hash, KEYS, "stream")
          chunk = hash.fetch("chunk_chars", 16)
          raise ScriptError, "stream.chunk_chars must be a positive integer" unless chunk.is_a?(Integer) && chunk >= 1

          pause = hash["pause_after_chars"]
          gate = Script.optional_string(hash["pause_gate"], "stream.pause_gate")
          raise ScriptError, "stream.pause_after_chars and stream.pause_gate go together" if pause.nil? != gate.nil?

          new(chunk_chars: chunk, delay_ms: Script.count(hash.fetch("delay_ms", 0), "stream.delay_ms"),
              pause_after_chars: pause.nil? ? nil : Script.count(pause, "stream.pause_after_chars"), pause_gate: gate)
        end
      end

      # When a response applies. Every key that is set must hold. `contains`, `last_message`, and
      # `tool_result` are substring matches; `tool`, `api`, and `model` are exact.
      class Match < T::Struct
        extend T::Sig

        const :contains, T.nilable(String), default: nil
        const :last_message, T.nilable(String), default: nil
        const :tool_result, T.nilable(String), default: nil
        const :tool, T.nilable(String), default: nil
        const :api, T.nilable(String), default: nil
        const :model, T.nilable(String), default: nil

        KEYS = %w[contains last_message tool_result tool api model].freeze

        sig { params(raw: T.untyped).returns(Match) }
        def self.parse(raw)
          return new if raw.nil?

          hash = Script.object(raw, "match")
          Script.unknown_keys!(hash, KEYS, "match")
          values = hash.to_h { |key, value| [key.to_sym, Script.optional_string(value, "match.#{key}")] }
          new(**values)
        end

        sig { params(view: RequestView).returns(T::Boolean) }
        def matches?(view)
          contains?(view.text, contains) && contains?(view.last_message_text, last_message) &&
            contains?(view.last_tool_result&.content, tool_result) && same?(view.last_tool_result&.tool, tool) &&
            same?(view.api, api) && same?(view.model, model)
        end

        private

        sig { params(actual: T.nilable(String), expected: T.nilable(String)).returns(T::Boolean) }
        def contains?(actual, expected)
          expected.nil? || (!actual.nil? && actual.include?(expected))
        end

        sig { params(actual: T.nilable(String), expected: T.nilable(String)).returns(T::Boolean) }
        def same?(actual, expected)
          expected.nil? || actual == expected
        end
      end

      # One scripted reply: assistant text and tool calls, or a provider error. `stream` only
      # applies when the request asks for a streamed answer.
      class Response < T::Struct
        extend T::Sig

        const :match, Match, default: Match.new
        const :text, String, default: ""
        const :tool_calls, T::Array[ToolCall], default: []
        const :usage, Usage, default: Usage.new
        const :stop_reason, T.nilable(String), default: nil
        const :hold, T.nilable(String), default: nil
        const :error, T.nilable(ErrorReply), default: nil
        const :repeat, T::Boolean, default: false
        const :stream, StreamOptions, default: StreamOptions.new

        KEYS = %w[match text tool_calls usage stop_reason hold error repeat stream].freeze

        sig { params(raw: T.untyped, index: Integer).returns(Response) }
        def self.parse(raw, index)
          hash = Script.object(raw, "responses[#{index}]")
          Script.unknown_keys!(hash, KEYS, "responses[#{index}]")
          calls = hash.fetch("tool_calls", [])
          raise ScriptError, "responses[#{index}].tool_calls must be a list" unless calls.is_a?(Array)

          new(match: Match.parse(hash["match"]), text: Script.optional_string(hash["text"], "text") || "",
              tool_calls: calls.map { |c| ToolCall.parse(c) }, usage: Usage.parse(hash["usage"]),
              stop_reason: Script.optional_string(hash["stop_reason"], "stop_reason"),
              hold: Script.optional_string(hash["hold"], "hold"),
              error: hash["error"].nil? ? nil : ErrorReply.parse(hash["error"]), repeat: hash["repeat"] == true,
              stream: StreamOptions.parse(hash["stream"]))
        end

        # This response with its tool calls' captured arguments filled from `tool_result`.
        sig { params(tool_result: T.nilable(String)).returns(Response) }
        def resolve(tool_result)
          Response.new(match: match, text: text, tool_calls: tool_calls.map { |call| call.resolve(tool_result) },
                       usage: usage, stop_reason: stop_reason, hold: hold, error: error, repeat: repeat,
                       stream: stream)
        end
      end

      # A per-test fixture: an ordered list of responses (format in docs/e2e.md). Each request
      # is answered by the first response not yet used whose `match` holds; `repeat: true`
      # responses are never used up.
      class Script < T::Struct
        extend T::Sig

        const :name, String, default: "unnamed"
        const :responses, T::Array[Response], default: []

        sig { params(raw: T.untyped).returns(Script) }
        def self.parse(raw)
          hash = object(raw, "script")
          unknown_keys!(hash, %w[name responses], "script")
          responses = hash.fetch("responses", [])
          raise ScriptError, "responses must be a list" unless responses.is_a?(Array)

          new(name: optional_string(hash["name"], "name") || "unnamed",
              responses: responses.each_with_index.map { |r, i| Response.parse(r, i) })
        end

        # Loads a YAML or JSON fixture file (JSON is valid YAML).
        sig { params(path: String).returns(Script) }
        def self.load_file(path)
          parse(YAML.safe_load_file(path))
        rescue Psych::SyntaxError => e
          raise ScriptError, "#{path}: #{e.message}"
        end

        sig { params(raw: T.untyped, where: String).returns(T::Hash[String, T.untyped]) }
        def self.object(raw, where)
          raise ScriptError, "#{where} must be a mapping" unless raw.is_a?(Hash)

          raw.transform_keys(&:to_s)
        end

        sig { params(hash: T::Hash[String, T.untyped], allowed: T::Array[String], where: String).void }
        def self.unknown_keys!(hash, allowed, where)
          extra = hash.keys - allowed
          raise ScriptError, "#{where}: unknown keys #{extra.join(', ')}" unless extra.empty?
        end

        sig { params(value: T.untyped, where: String).returns(T.nilable(String)) }
        def self.optional_string(value, where)
          return nil if value.nil?
          raise ScriptError, "#{where} must be a string" unless value.is_a?(String)

          value
        end

        sig { params(value: T.untyped, where: String).returns(Integer) }
        def self.count(value, where)
          raise ScriptError, "#{where} must be a non-negative integer" unless value.is_a?(Integer) && value >= 0

          value
        end
      end
    end
  end
end
