# typed: strict
# frozen_string_literal: true

require "json"
require "uri"
require "sorbet-runtime"
require "fleet/testing/fake_llm/script"
require "fleet/testing/fake_llm/request_view"
require "fleet/testing/fake_llm/renderer"
require "fleet/testing/fake_llm/stream_renderer"
require "fleet/testing/fake_llm/stream_body"

module Fleet
  module Testing
    module FakeLLM
      # A Rack app that stands in for the model providers in end-to-end tests (docs/e2e.md).
      #
      # Provider endpoints, answered from the loaded Script:
      #   POST /v1/messages                 Anthropic Messages API; SSE when the body says `stream: true`
      #   POST /v1/chat/completions         OpenAI-compatible chat completions (OpenAI, Triton, vLLM);
      #                                     SSE chunks when the body says `stream: true`
      #   POST /model/<id>/converse         Bedrock Converse; SigV4 is not checked
      #   POST /model/<id>/converse-stream  Bedrock ConverseStream, AWS event-stream messages
      #   GET  /v1/models              model listing for RubyLLM's registry refresh
      # Control endpoints, used by specs:
      #   PUT  /_fake/script           load a script (JSON body); clears the log and gates
      #   POST /_fake/reset            empty script, log, and gates
      #   GET  /_fake/requests         every provider request received, in order
      #   POST /_fake/gates/<name>     release responses that declare `hold: <name>`
      #   GET  /_fake/health
      #
      # A request that no response matches gets a 400, which the brain treats as a
      # non-retryable request error, so the run fails fast and says why.
      class App
        extend T::Sig

        Env = T.type_alias { T::Hash[String, T.untyped] }
        RackResponse = T.type_alias { [Integer, T::Hash[String, String], T.any(T::Array[String], StreamBody)] }
        Clock = T.type_alias { T.proc.returns(Integer) }

        DEFAULT_MODELS = %w[claude-sonnet-4-5 claude-haiku-4-5 claude-sonnet-5-5 claude-haiku-5-5].freeze
        RECORDED_HEADERS = T.let({ "HTTP_ANTHROPIC_VERSION" => "anthropic-version",
                                   "HTTP_ANTHROPIC_BETA" => "anthropic-beta" }.freeze, T::Hash[String, String])
        SECRET_HEADERS = T.let({ "HTTP_X_API_KEY" => "x-api-key", "HTTP_AUTHORIZATION" => "authorization",
                                 "HTTP_X_AMZ_SECURITY_TOKEN" => "x-amz-security-token" }.freeze,
                               T::Hash[String, String])
        # A SigV4 Authorization header keeps its access key id, scope and signed headers, which
        # are not secret, so specs can tell which credentials signed a Converse request.
        SIGV4 = /\AAWS4-HMAC-SHA256 (Credential=[^,]+, SignedHeaders=[^,]+), Signature=\h+\z/
        MONOTONIC_MS = T.let(-> { Integer(Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond)) }, Clock)
        CONVERSE_PATH = %r{\A/model/([^/]+)/converse(-stream)?\z}

        sig { params(models: T::Array[String], hold_timeout_ms: Integer, clock: Clock).void }
        def initialize(models: DEFAULT_MODELS, hold_timeout_ms: 120_000, clock: MONOTONIC_MS)
          @models = models
          @hold_timeout_ms = hold_timeout_ms
          @clock = clock
          @mutex = T.let(Mutex.new, Mutex)
          @gate_opened = T.let(ConditionVariable.new, ConditionVariable)
          @script = T.let(Script.new, Script)
          @used = T.let([], T::Array[Integer])
          @log = T.let([], T::Array[T::Hash[String, T.untyped]])
          @open_gates = T.let([], T::Array[String])
          @gate = T.let(->(name) { wait_for_gate(name) }, StreamBody::Gate)
        end

        sig { params(script: Script).void }
        def load(script)
          @mutex.synchronize do
            @script = script
            @used = []
            @log = []
            @open_gates = []
          end
        end

        sig { returns(T::Array[T::Hash[String, T.untyped]]) }
        def requests
          @mutex.synchronize { JSON.parse(JSON.generate(@log)) }
        end

        sig { params(name: String).void }
        def open_gate(name)
          @mutex.synchronize do
            @open_gates << name unless @open_gates.include?(name)
            @gate_opened.broadcast
          end
        end

        sig { params(env: Env).returns(RackResponse) }
        def call(env)
          method = env["REQUEST_METHOD"].to_s
          path = env["PATH_INFO"].to_s
          return control(method, path, env) if path.start_with?("/_fake/")

          converse = CONVERSE_PATH.match(path)
          if method == "POST" && converse
            return chat(RequestView::BEDROCK, env, model: URI.decode_uri_component(T.must(converse[1])),
                                                   converse_stream: !converse[2].nil?)
          end

          case [method, path]
          when ["POST", "/v1/messages"] then chat(RequestView::ANTHROPIC, env)
          when ["POST", "/v1/chat/completions"] then chat(RequestView::OPENAI, env)
          when ["GET", "/v1/models"] then json(200, Renderer.models(@models, created_at: 1_767_225_600))
          else no_route(method, path)
          end
        end

        private

        sig { params(method: String, path: String, env: Env).returns(RackResponse) }
        def control(method, path, env)
          case [method, path]
          when ["PUT", "/_fake/script"], ["POST", "/_fake/script"] then load_script(env)
          when ["POST", "/_fake/reset"]
            load(Script.new)
            json(200, { "reset" => true })
          when ["GET", "/_fake/requests"] then json(200, { "requests" => requests })
          when ["GET", "/_fake/health"]
            json(200, { "ok" => true, "script" => @script.name, "requests" => @log.size })
          else gate(method, path)
          end
        end

        sig { params(method: String, path: String).returns(RackResponse) }
        def gate(method, path)
          name = path.delete_prefix("/_fake/gates/")
          return no_route(method, path) if method != "POST" || name == path

          open_gate(name)
          json(200, { "opened" => name })
        end

        sig { params(env: Env).returns(RackResponse) }
        def load_script(env)
          script = Script.parse(JSON.parse(read_body(env)))
          load(script)
          json(200, { "name" => script.name, "responses" => script.responses.size })
        rescue JSON::ParserError, ScriptError => e
          json(422, { "error" => e.message })
        end

        # Streamed when the body asks (`stream: true`) or, for Bedrock, on the converse-stream path.
        sig { params(api: String, env: Env, model: T.nilable(String), converse_stream: T::Boolean).returns(RackResponse) }
        def chat(api, env, model: nil, converse_stream: false)
          body = JSON.parse(read_body(env))
          return invalid_body(api, "must be a JSON object") unless body.is_a?(Hash)

          view = RequestView.new(api, body, model)
          entry, response = record(view, env)
          reply(view, entry, response, streaming: converse_stream || body["stream"] == true)
        rescue JSON::ParserError
          invalid_body(api, "is not JSON")
        end

        # Logs the request and claims the first unused response whose match holds.
        sig { params(view: RequestView, env: Env).returns([T::Hash[String, T.untyped], T.nilable(Response)]) }
        def record(view, env)
          @mutex.synchronize do
            index = @script.responses.each_index.find do |i|
              !@used.include?(i) && T.must(@script.responses[i]).match.matches?(view)
            end
            response = index.nil? ? nil : @script.responses[index]
            @used << index if index && response && !response.repeat
            entry = { "seq" => @log.size + 1, "api" => view.api, "path" => env["PATH_INFO"].to_s,
                      "headers" => headers(env), "body" => view.body, "response_index" => index,
                      "hold" => response&.hold, "status" => nil }
            @log << entry
            [entry, response]
          end
        end

        sig do
          params(view: RequestView, entry: T::Hash[String, T.untyped], response: T.nilable(Response),
                 streaming: T::Boolean).returns(RackResponse)
        end
        def reply(view, entry, response, streaming:)
          seq = T.cast(entry["seq"], Integer)
          if response.nil?
            tail = view.text[-300..] || view.text
            return invalid(view, entry, "no scripted response matches request ##{seq} (script " \
                                        "#{@script.name.inspect}); conversation ends: #{tail}")
          end

          hold = response.hold
          if hold && !wait_for_gate(hold)
            return invalid(view, entry, "gate #{hold.inspect} was not released within #{@hold_timeout_ms}ms")
          end

          failure = response.error
          return settle(entry, error(view.api, failure.status, failure.type, failure.message)) if failure

          answer(view, entry, response, seq, streaming: streaming)
        end

        # The scripted answer, its captured arguments filled from this request's last tool result.
        # A streamed answer is a StreamBody; its pause gate is waited for while it is written.
        sig do
          params(view: RequestView, entry: T::Hash[String, T.untyped], response: Response, seq: Integer,
                 streaming: T::Boolean).returns(RackResponse)
        end
        def answer(view, entry, response, seq, streaming:)
          resolved = response.resolve(view.last_tool_result&.content)
          return settle(entry, StreamBody.rack(StreamRenderer.render(view, resolved, seq: seq), gate: @gate)) if
            streaming

          settle(entry, json(200, Renderer.success(view.api, resolved, model: view.model, seq: seq)))
        rescue ScriptError => e
          invalid(view, entry, e.message)
        end

        # A 400 the brain treats as non-retryable, so the run fails at once with this message.
        sig { params(view: RequestView, entry: T::Hash[String, T.untyped], message: String).returns(RackResponse) }
        def invalid(view, entry, message)
          settle(entry, error(view.api, 400, "invalid_request_error", "fake-llm: #{message}"))
        end

        sig { params(name: String).returns(T::Boolean) }
        def wait_for_gate(name)
          deadline = @clock.call + @hold_timeout_ms
          @mutex.synchronize do
            until @open_gates.include?(name)
              remaining = deadline - @clock.call
              return false unless remaining.positive?

              @gate_opened.wait(@mutex, Rational(remaining, 1000))
            end
            true
          end
        end

        sig { params(entry: T::Hash[String, T.untyped], response: RackResponse).returns(RackResponse) }
        def settle(entry, response)
          @mutex.synchronize { entry["status"] = response[0] }
          response
        end

        sig { params(env: Env).returns(T::Hash[String, String]) }
        def headers(env)
          recorded = RECORDED_HEADERS.each_with_object({}) do |(key, name), out|
            out[name] = env[key].to_s if env.key?(key)
          end
          SECRET_HEADERS.each { |key, name| recorded[name] = "[redacted]" if env.key?(key) }
          sigv4 = SIGV4.match(env["HTTP_AUTHORIZATION"].to_s)
          recorded["authorization"] = "AWS4-HMAC-SHA256 #{sigv4[1]}, Signature=[redacted]" if sigv4
          recorded
        end

        sig { params(env: Env).returns(String) }
        def read_body(env)
          input = env["rack.input"]
          input.nil? ? "" : input.read.to_s
        end

        sig { params(api: String, problem: String).returns(RackResponse) }
        def invalid_body(api, problem)
          error(api, 400, "invalid_request_error", "fake-llm: body #{problem}")
        end

        sig { params(api: String, status: Integer, type: String, message: String).returns(RackResponse) }
        def error(api, status, type, message)
          json(status, Renderer.error(api, type: type, message: message))
        end

        sig { params(method: String, path: String).returns(RackResponse) }
        def no_route(method, path)
          json(404, { "error" => "fake-llm: no route for #{method} #{path}" })
        end

        sig { params(status: Integer, body: T::Hash[String, T.untyped]).returns(RackResponse) }
        def json(status, body)
          [status, { "content-type" => "application/json" }, [JSON.generate(body)]]
        end
      end
    end
  end
end
