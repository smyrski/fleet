# typed: strict
# frozen_string_literal: true

require "json"
require "logger"
require "net/http"
require "uri"
require "sorbet-runtime"
require "fleet/contracts"
require "fleet/sandbox/appa/wire"

module Fleet
  module Sandbox
    module Appa
      class Error < StandardError; end

      # Hook client for the appa-runtime sidecar (design §9.6, ADR-0008); the wire itself
      # is in Wire. The runtime has no observe mode of its own (no such key in
      # appa-policy/src/raw.rs), so observe is purely client side.
      #
      # Enforcement:
      #   enforce  every decision is binding; an unreachable runtime, a non-2xx reply or an
      #            unparseable body denies the call (fail closed).
      #   observe  decisions are logged and never block; an unreachable runtime allows the
      #            call with a warning so a new agent's contracts can be tuned on real runs.
      class Client
        extend T::Sig

        ENFORCE = "enforce"
        OBSERVE = "observe"

        sig { returns(String) }
        attr_reader :enforcement

        # `timeout` matches the upstream hook clients' 120 s authorization budget.
        sig do
          params(url: String, enforcement: String, session_id: String, logger: Logger, timeout: Float).void
        end
        def initialize(url:, enforcement:, session_id:, logger: Logger.new($stderr), timeout: 120.0)
          raise ArgumentError, "enforcement must be enforce or observe" unless [ENFORCE, OBSERVE].include?(enforcement)

          @url = T.let(URI.parse(url), URI::Generic)
          @enforcement = enforcement
          @session_id = session_id
          @logger = logger
          @timeout = timeout
        end

        sig { returns(T::Boolean) }
        def enforce?
          @enforcement == ENFORCE
        end

        sig { returns(T::Boolean) }
        def healthy?
          response = http.get(Wire::HEALTH_PATH)
          response.code.start_with?("2")
        rescue StandardError
          false
        end

        # ---- lifecycle events --------------------------------------------------------------

        # Raises in enforce mode when the runtime cannot be reached or refuses the session:
        # without a session every call would fail closed anyway, so failing fast is clearer.
        # No principal is sent: the runtime accepts one only when started with
        # APPA_SESSION_PRINCIPAL=wire, and it must be an address (appa-runtime/src/hooks.rs).
        sig { void }
        def session_start
          body = post("session_start", {})
          return unless enforce? && (body.nil? || body["decision"] == Wire::REFUSE)

          detail = body.nil? ? "runtime unreachable" : Wire.refusal(body)
          raise Error, "appa session_start failed: #{detail}"
        end

        sig { params(text: String).void }
        def prompt(text:)
          post("prompt", Wire.prompt(text: text))
        end

        sig { void }
        def turn_end
          post("turn_end", {})
        end

        # ---- tool events -------------------------------------------------------------------

        sig { params(call: Fleet::Contracts::ToolCall, tool: Fleet::Contracts::ToolSchema).returns(Wire::CallDecision) }
        def tool_call(call, tool)
          body = post("tool_call", Wire.tool_call(call, tool))
          decision = if body.nil?
                       Wire::CallDecision.new(action: "deny", explanation: "appa runtime unreachable")
                     else
                       Wire.parse_call_decision(body)
                     end
          @logger.info("appa tool_call #{tool.name} (#{call.id}): #{decision.action} #{decision.explanation}".strip)
          enforce? ? decision : observed(decision)
        end

        # Returns the output the model should see: the original, or a replacement / block
        # when the runtime says so (enforce only).
        sig do
          params(call: Fleet::Contracts::ToolCall, tool: Fleet::Contracts::ToolSchema,
                 output: Fleet::Contracts::ToolInvokeOutput).returns(Fleet::Contracts::ToolInvokeOutput)
        end
        def tool_result(call, tool, output)
          body = post("tool_result", Wire.tool_result(call, tool, output))
          decision = if body.nil?
                       Wire::ResultDecision.new(kind: Wire::BLOCK, explanation: "appa runtime unreachable")
                     else
                       Wire.parse_result_decision(body)
                     end
          @logger.info("appa tool_result #{tool.name} (#{call.id}): #{decision.kind} #{decision.explanation}".strip)
          return output unless enforce?

          apply_result_decision(decision, output)
        end

        # ---- remedies ----------------------------------------------------------------------

        # Executes the offer the model chose (Wire, "Remedies"): vouch with a tool_call for
        # the runtime's control tool, run it on /mcp, report its result. `timeout` bounds
        # the /mcp call, which lasts as long as the plan does (an authority consult is
        # answered at once: a person's wait is the workflow's). The reply is what the model
        # reads next; any answer but pass_control to the vouch comes back as a denial.
        sig do
          params(call: Fleet::Contracts::ToolCall, tool: Fleet::Contracts::ToolSchema, timeout: Integer)
            .returns(Fleet::Contracts::ToolInvokeOutput)
        end
        def execute_remedy(call, tool, timeout:)
          fields = Wire.tool_call(call, tool)
          body = post("tool_call", fields)
          return remedy_output(Fleet::Contracts::ToolStatus::ERROR, "appa runtime unreachable") if body.nil?

          unless body["decision"] == Wire::PASS_CONTROL
            decision = Wire.parse_call_decision(body).to_policy_decision
            return Fleet::Contracts::ToolInvokeOutput.new(status: Fleet::Contracts::ToolStatus::DENIED,
                                                          content: decision.reason, decision: decision)
          end

          text, error = remedy_reply(call.arguments, timeout)
          @logger.info("appa remedy #{call.arguments['offer_id']} (#{call.id}): #{error ? 'error' : 'ok'} #{text}")
          outcome = error ? { "status" => "failure", "message" => text } : { "status" => "success", "body" => text }
          post("tool_result", fields.merge("outcome" => outcome))
          remedy_output(error ? Fleet::Contracts::ToolStatus::ERROR : Fleet::Contracts::ToolStatus::OK, text)
        end

        private

        sig { params(status: String, text: String).returns(Fleet::Contracts::ToolInvokeOutput) }
        def remedy_output(status, text)
          Fleet::Contracts::ToolInvokeOutput.new(status: status, content: text, total_bytes: text.bytesize)
        end

        # The runtime's answer to the remedy as [text, error?]: initialize, initialized,
        # tools/call on /mcp, each its own request carrying the session the runtime issued.
        sig { params(arguments: T::Hash[String, T.untyped], timeout: Integer).returns([String, T::Boolean]) }
        def remedy_reply(arguments, timeout)
          connection = http(timeout)
          headers = { "Content-Type" => "application/json", "Accept" => "application/json, text/event-stream" }
          opened = connection.post(Wire::MCP_PATH, Wire.rpc(1, "initialize", Wire.initialize_params), headers)
          return ["appa runtime refused the remedy session: HTTP #{opened.code}", true] unless opened.code == "200"

          session = opened[Wire::SESSION_HEADER]
          headers = headers.merge("MCP-Protocol-Version" => Wire::MCP_PROTOCOL_VERSION)
          headers[Wire::SESSION_HEADER] = session if session
          connection.post(Wire::MCP_PATH, Wire.rpc(nil, "notifications/initialized"), headers)
          answer = connection.post(Wire::MCP_PATH, Wire.rpc(2, "tools/call", Wire.remedy_params(arguments)), headers)
          response = answer.code == "200" ? Wire.rpc_response(answer.body.to_s, 2) : nil
          return Wire.remedy_reply(response) if response

          ["appa runtime gave no remedy answer: HTTP #{answer.code}", true]
        rescue SystemCallError, IOError, Timeout::Error, Net::HTTPExceptions => e
          ["appa runtime unreachable: #{e.class}: #{e.message}", true]
        end

        sig { params(decision: Wire::CallDecision).returns(Wire::CallDecision) }
        def observed(decision)
          return decision if decision.allowed?

          @logger.warn("appa observe mode: would #{decision.action} (#{decision.explanation}); allowing")
          Wire::CallDecision.new(action: "allow", explanation: "observed: #{decision.action} #{decision.explanation}",
                                 remedies: decision.remedies, raw: decision.raw)
        end

        sig do
          params(decision: Wire::ResultDecision, output: Fleet::Contracts::ToolInvokeOutput)
            .returns(Fleet::Contracts::ToolInvokeOutput)
        end
        def apply_result_decision(decision, output)
          if decision.blocked?
            policy = Fleet::Contracts::PolicyDecision.new(action: "deny", source: "appa", reason: decision.explanation)
            Fleet::Contracts::ToolInvokeOutput.new(status: Fleet::Contracts::ToolStatus::DENIED, decision: policy,
                                                   duration_ms: output.duration_ms, exit_code: output.exit_code,
                                                   credentials_used: output.credentials_used)
          elsif decision.replaces?
            replaced = output.to_h.merge("content" => decision.output.to_s, "content_ref" => nil,
                                         "total_bytes" => decision.output.to_s.bytesize)
            Fleet::Contracts::ToolInvokeOutput.from_hash(replaced)
          else
            output
          end
        end

        # POSTs one hook event. Returns the decision object from a 200, or the `refuse`
        # object from a 409; nil (no answer) for anything else: unreachable, another status,
        # or a body that is not a JSON object with a decision.
        sig { params(event: String, fields: T::Hash[String, T.untyped]).returns(T.nilable(T::Hash[String, T.untyped])) }
        def post(event, fields)
          response = http.post(Wire::HOOK_PATH, Wire.envelope(event, @session_id, fields),
                               { "Content-Type" => "application/json", "Accept" => "application/json" })
          parsed = %w[200 409].include?(response.code) ? JSON.parse(response.body.to_s) : nil
          return parsed if parsed.is_a?(Hash) && (response.code == "200" || parsed["decision"] == Wire::REFUSE) &&
                           parsed.key?("decision")

          @logger.warn("appa #{event}: HTTP #{response.code} #{response.body.to_s[0, 200]}".strip)
          nil
        rescue SystemCallError, IOError, Timeout::Error, JSON::ParserError, Net::HTTPExceptions => e
          @logger.warn("appa #{event}: #{e.class}: #{e.message}")
          nil
        end

        sig { params(timeout: T.any(Float, Integer)).returns(Net::HTTP) }
        def http(timeout = @timeout)
          connection = Net::HTTP.new(@url.host.to_s, @url.port)
          connection.use_ssl = @url.scheme == "https"
          connection.open_timeout = @timeout
          connection.read_timeout = timeout
          connection.write_timeout = @timeout
          connection
        end
      end
    end
  end
end
