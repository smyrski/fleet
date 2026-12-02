# typed: strict
# frozen_string_literal: true

require "json"
require "sorbet-runtime"
require "fleet/contracts"
require "fleet/appa_identity"

module Fleet
  module Sandbox
    module Appa
      # The only place that knows the OpenAPPA runtime's hook wire (ADR-0008). Verified
      # against OpenAPPA v0.38.1 (commit 790a2de), appa-runtime-api/src/wire.rs, with the
      # server in appa-runtime/src/main.rs + hooks.rs and the Go kagent client in
      # integrations/kagent/appa-kagent-adk-go as the reference client. File and line
      # references are in the ADR's appendix.
      #
      #   POST /hook          one endpoint; the event is a body field. No auth header.
      #   { "protocol": 1, "adapter": "kagent", "event": "<event>", "root_id": "<run id>",
      #     ...only the fields that event reads; any other field is refused (409) }
      #
      #   session_start  root_id                        -> ack | context | refuse
      #   prompt         root_id, text                  -> ack | context | block | refuse
      #   tool_call      root_id, tool, arguments, call_id
      #                  -> allow_call | deny_call {feedback, offers[], review[]} | pass_control | refuse
      #   tool_result    root_id, tool, arguments, call_id, outcome
      #                  outcome = {status: success, body} | {status: failure, message}
      #                          | {status: indeterminate}
      #                  -> ack | deliver_value {value} | replace_output {output} | block {reason}
      #                     | context {text} | refuse
      #   turn_end       root_id                        -> ack (closes calls released but never
      #                                                        reported; sent once per Fleet turn)
      #
      #   Every answer is { "protocol": 1, "decision": "<name>", ... }. HTTP 200 carries a
      #   decision, 409 a `refuse` {class, detail} (or {error} for a malformed event), 400 an
      #   unreadable body. Fleet treats anything but a well-formed 200, or a 409 refuse, as
      #   no answer, and no answer fails closed (as the upstream hook clients do).
      #
      #   GET /health -> 200 "ok" (public). /status, /reload, /policy-key are loopback only.
      #
      # Not used by Fleet: the child_* / spawn_* events. They bind a child to a spawn the
      # runtime released for a kagent `agent:<ns>/<agent>` tool; Fleet's `spawn_subagent`
      # is a built-in, so its result is an ordinary tool_result.
      #
      # Remedies (checked against the v0.38.1 runtime, appa-runtime/src/mcp.rs and
      # integrations/kagent/IMPLEMENTATION.md "Remedy-plan execution"): a deny_call quotes
      # offer ids in `feedback`, and `offers` lists them with no kind. The model picks one
      # and calls `execute_remedy_plan(offer_id)`; the sandbox then
      #   1. posts a tool_call for `appa:execute_remedy_plan` with those arguments, which
      #      the runtime answers `pass_control` and vouches for (any other answer stands),
      #   2. calls the MCP tool `execute_remedy_plan` on POST /mcp (streamable HTTP:
      #      initialize, notifications/initialized, tools/call; answers are SSE), where the
      #      runtime executes the plan: it consults an authority (the relay, then the
      #      gateway), arms a sanitizer, or accepts a narrowing, and answers text such as
      #      "[appa] Authorized. Call the <tool> tool with exactly these arguments ..." (or,
      #      while the gateway's approval is pending, "[appa] authority fleet-approval gave
      #      no answer; the offer stands and may be executed again"),
      #   3. posts the control tool's tool_result, which the runtime acks.
      # The model then proposes the original call again, which the runtime now allows; an
      # admitted sanitizer's rewrite comes back on that call's tool_result as deliver_value.
      # Runtime text names tools by their raw spelling; AppaIdentity.for_model spells them
      # back before the model reads it.
      module Wire
        extend T::Sig

        PROTOCOL = 1
        HOOK_PATH = "/hook"
        HEALTH_PATH = "/health"
        MCP_PATH = "/mcp"
        MCP_PROTOCOL_VERSION = "2025-06-18"
        SESSION_HEADER = "Mcp-Session-Id"

        ALLOW = "allow_call"
        DENY = "deny_call"
        PASS_CONTROL = "pass_control"
        REFUSE = "refuse"
        ACK = "ack"
        CONTEXT = "context"
        DELIVER_VALUE = "deliver_value"
        REPLACE_OUTPUT = "replace_output"
        BLOCK = "block"

        # What the runtime said about a tool_call event.
        class CallDecision < T::Struct
          const :action, String # allow | deny | pass_control
          const :explanation, String, default: ""
          const :remedies, T::Array[Fleet::Contracts::Remedy], default: []
          const :raw, T::Hash[String, T.untyped], default: {}

          extend T::Sig

          sig { returns(T::Boolean) }
          def allowed?
            action == "allow"
          end

          sig { params(source: String).returns(Fleet::Contracts::PolicyDecision) }
          def to_policy_decision(source: "appa")
            Fleet::Contracts::PolicyDecision.new(action: allowed? ? "allow" : "deny", source: source,
                                                 reason: explanation, remedies: remedies)
          end
        end

        # What the runtime said about a tool_result event.
        class ResultDecision < T::Struct
          const :kind, String # ack | context | deliver_value | replace_output | block
          const :output, T.nilable(String), default: nil
          const :explanation, String, default: ""

          extend T::Sig

          sig { returns(T::Boolean) }
          def replaces?
            [DELIVER_VALUE, REPLACE_OUTPUT].include?(kind) && !output.nil?
          end

          sig { returns(T::Boolean) }
          def blocked?
            kind == BLOCK
          end
        end

        # ---- request bodies -------------------------------------------------------------

        sig { params(event: String, root_id: String, fields: T::Hash[String, T.untyped]).returns(String) }
        def self.envelope(event, root_id, fields = {})
          JSON.generate({ "protocol" => PROTOCOL, "adapter" => AppaIdentity::ADAPTER, "event" => event,
                          "root_id" => root_id }.merge(fields))
        end

        sig { params(text: String).returns(T::Hash[String, T.untyped]) }
        def self.prompt(text:)
          { "text" => text }
        end

        sig do
          params(call: Fleet::Contracts::ToolCall, tool: Fleet::Contracts::ToolSchema)
            .returns(T::Hash[String, T.untyped])
        end
        def self.tool_call(call, tool)
          { "tool" => AppaIdentity.raw(tool), "arguments" => call.arguments, "call_id" => call.id }
        end

        # The result event repeats the call's tool and arguments (wire.rs `into_event`).
        sig do
          params(call: Fleet::Contracts::ToolCall, tool: Fleet::Contracts::ToolSchema,
                 output: Fleet::Contracts::ToolInvokeOutput).returns(T::Hash[String, T.untyped])
        end
        def self.tool_result(call, tool, output)
          tool_call(call, tool).merge("outcome" => outcome(output))
        end

        # One shape per status (wire.rs `WireOutcome`): success carries `body`, failure
        # carries `message`, indeterminate carries neither.
        sig { params(output: Fleet::Contracts::ToolInvokeOutput).returns(T::Hash[String, T.untyped]) }
        def self.outcome(output)
          case output.status
          when Fleet::Contracts::ToolStatus::OK then { "status" => "success", "body" => output.content }
          when Fleet::Contracts::ToolStatus::UNKNOWN_OUTCOME then { "status" => "indeterminate" }
          else { "status" => "failure", "message" => output.content.empty? ? output.status : output.content }
          end
        end

        # ---- response parsing -----------------------------------------------------------

        sig { params(body: T::Hash[String, T.untyped]).returns(CallDecision) }
        def self.parse_call_decision(body)
          case body["decision"].to_s
          when ALLOW then CallDecision.new(action: "allow", raw: body)
          when PASS_CONTROL then CallDecision.new(action: "pass_control", raw: body)
          when DENY
            CallDecision.new(action: "deny", explanation: AppaIdentity.for_model(body["feedback"].to_s),
                             remedies: parse_offers(body["offers"], body["review"]), raw: body)
          else CallDecision.new(action: "deny", explanation: refusal(body), raw: body)
          end
        end

        # Offers carry an id and, at most, a return route or an input sanitizer; an offer
        # whose plan asks a human authority also appears in `review` with the text to show.
        sig { params(offers: T.untyped, review: T.untyped).returns(T::Array[Fleet::Contracts::Remedy]) }
        def self.parse_offers(offers, review)
          reviews = Array(review).grep(Hash).to_h { |r| [r["offer_id"].to_s, r["text"]&.to_s] }
          Array(offers).filter_map do |offer|
            next unless offer.is_a?(Hash) && offer["offer_id"]

            offer_id = offer["offer_id"].to_s
            kind, name, hint = offer_kind(offer)
            Fleet::Contracts::Remedy.new(kind: reviews.key?(offer_id) ? "authority" : kind, name: name,
                                         offer_id: offer_id, hint: reviews[offer_id] || hint)
          end
        end

        sig { params(offer: T::Hash[String, T.untyped]).returns([String, T.nilable(String), T.nilable(String)]) }
        def self.offer_kind(offer)
          sanitizer = offer["input_sanitizer"]
          return ["sanitizer", sanitizer["name"]&.to_s, sanitizer["description"]&.to_s] if sanitizer.is_a?(Hash)

          returns = offer["returns"]
          return ["subagent", returns["sanitizer"]&.to_s, nil] if returns.is_a?(Hash)
          return ["subagent", nil, nil] if returns.is_a?(String)

          ["offer", nil, nil]
        end

        sig { params(body: T::Hash[String, T.untyped]).returns(ResultDecision) }
        def self.parse_result_decision(body)
          kind = body["decision"].to_s
          case kind
          when DELIVER_VALUE then ResultDecision.new(kind: kind, output: delivered(body["value"]))
          when REPLACE_OUTPUT then ResultDecision.new(kind: kind, output: spelled(body["output"]))
          when BLOCK then ResultDecision.new(kind: kind, explanation: AppaIdentity.for_model(body["reason"].to_s))
          when ACK, CONTEXT then ResultDecision.new(kind: kind, explanation: body["text"].to_s)
          else ResultDecision.new(kind: BLOCK, explanation: refusal(body))
          end
        end

        # `value` is the admitted result body as it crossed: the JSON text of what the
        # tool_result's `outcome.body` carried (a RawValue upstream; the v0.38.1 runtime
        # answers a redacted string body as `"\"... [redacted-secret] ...\""`). Fleet sends
        # the body as a JSON string, so a string is unwrapped; anything else stays JSON text.
        sig { params(value: T.untyped).returns(T.nilable(String)) }
        def self.delivered(value)
          return nil if value.nil?

          parsed = JSON.parse(value.to_s)
          parsed.is_a?(String) ? parsed : value.to_s
        rescue JSON::ParserError
          value.to_s
        end

        # `replace_output` carries the runtime's own words, which name tools by their raw
        # spelling.
        sig { params(output: T.untyped).returns(T.nilable(String)) }
        def self.spelled(output)
          output.nil? ? nil : AppaIdentity.for_model(output.to_s)
        end

        # ---- remedy execution (POST /mcp) ------------------------------------------------

        sig { params(id: T.nilable(Integer), method: String, params: T::Hash[String, T.untyped]).returns(String) }
        def self.rpc(id, method, params = {})
          message = T.let({ "jsonrpc" => "2.0", "method" => method, "params" => params }, T::Hash[String, T.untyped])
          message["id"] = id unless id.nil?
          JSON.generate(message)
        end

        sig { returns(T::Hash[String, T.untyped]) }
        def self.initialize_params
          { "protocolVersion" => MCP_PROTOCOL_VERSION, "capabilities" => {},
            "clientInfo" => { "name" => "fleet-sandbox", "version" => "1" } }
        end

        sig { params(arguments: T::Hash[String, T.untyped]).returns(T::Hash[String, T.untyped]) }
        def self.remedy_params(arguments)
          { "name" => AppaIdentity::REMEDY_TOOL, "arguments" => arguments }
        end

        # The JSON-RPC response with `id` in an MCP HTTP answer: plain JSON, or an SSE
        # stream of `data:` lines (the runtime streams even a single answer).
        sig { params(body: String, id: Integer).returns(T.nilable(T::Hash[String, T.untyped])) }
        def self.rpc_response(body, id)
          texts = body.lstrip.start_with?("{") ? [body] : body.lines.filter_map { |l| l[/\Adata:\s?(.+)/, 1] }
          texts.each do |text|
            parsed = JSON.parse(text)
            return parsed if parsed.is_a?(Hash) && parsed["id"] == id
          rescue JSON::ParserError
            next
          end
          nil
        end

        # A tools/call response as [text for the model, error?]; a JSON-RPC error is an error.
        sig { params(response: T::Hash[String, T.untyped]).returns([String, T::Boolean]) }
        def self.remedy_reply(response)
          error = response["error"]
          return ["appa remedy failed: #{error.is_a?(Hash) ? error['message'] : error}", true] if error

          result = response["result"].is_a?(Hash) ? response["result"] : {}
          texts = Array(result["content"]).grep(Hash).filter_map { |c| c["text"] if c["type"] == "text" }
          [AppaIdentity.for_model(texts.join("\n")), result["isError"] == true]
        end

        sig { params(body: T::Hash[String, T.untyped]).returns(String) }
        def self.refusal(body)
          if body["decision"] == REFUSE
            "appa refused (#{body['class']}): #{body['detail']}"
          else
            "appa answered #{body['decision'].inspect}"
          end
        end
      end
    end
  end
end
