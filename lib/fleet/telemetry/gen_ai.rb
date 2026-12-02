# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/contracts"
require "fleet/telemetry"

module Fleet
  module Telemetry
    # Spans for model and tool calls, named and tagged after the OpenTelemetry GenAI and
    # MCP semantic conventions: `chat <model>` (gen_ai.operation.name, gen_ai.provider.name,
    # gen_ai.request.model / gen_ai.response.model, gen_ai.usage.* token counts including
    # cache reads and writes, gen_ai.response.finish_reasons, gen_ai.conversation.id as the
    # run id), `execute_tool <tool>` (gen_ai.tool.name, gen_ai.tool.call.id) and
    # `tools/call <tool>` (mcp.method.name). Fleet adds the run id, the turn and the cost
    # in integer USD micros. Never prompts, model text, tool arguments or tool output.
    module GenAi
      extend T::Sig

      # Fleet provider slugs to gen_ai.provider.name values where the convention names them.
      PROVIDERS = T.let({ "bedrock" => "aws.bedrock", "gemini" => "gcp.gemini", "vertexai" => "gcp.vertex_ai",
                          "azure" => "azure.ai.openai" }.freeze, T::Hash[String, String])

      # Tool statuses that are failures; a denial or a pending approval is a policy outcome.
      FAILED = T.let([Contracts::ToolStatus::ERROR, Contracts::ToolStatus::TIMEOUT,
                      Contracts::ToolStatus::UNKNOWN_OUTCOME].freeze, T::Array[String])

      Block = T.type_alias { T.proc.params(span: Span).returns(T.untyped) }

      # One model completion of a run's turn (the brain's llm.complete activity).
      sig { params(input: Contracts::LlmCompleteInput, blk: Block).returns(T.untyped) }
      def self.chat(input, &blk)
        model = input.model.primary
        attributes = { "gen_ai.operation.name" => "chat", "gen_ai.request.model" => model,
                       "gen_ai.request.max_tokens" => input.model.params.max_output_tokens,
                       "gen_ai.conversation.id" => input.run_id, "fleet.run_id" => input.run_id,
                       "fleet.turn" => input.turn }
        Telemetry.span("chat #{model}", kind: :client, attributes: attributes) { |span| blk.call(span) }
      end

      # What the provider answered: the candidate that served it, tokens and cost.
      sig { params(span: Span, output: Contracts::LlmCompleteOutput).void }
      def self.completed(span, output)
        usage = output.usage
        span.set({ "gen_ai.provider.name" => provider_name(output.provider),
                   "gen_ai.response.model" => output.model_used,
                   "gen_ai.usage.input_tokens" => usage.input_tokens,
                   "gen_ai.usage.output_tokens" => usage.output_tokens,
                   "gen_ai.usage.cache_read.input_tokens" => usage.cached_tokens,
                   "gen_ai.usage.cache_creation.input_tokens" => usage.cache_creation_tokens,
                   "gen_ai.response.finish_reasons" => [output.stop_reason],
                   "fleet.cost.usd_micros" => output.cost_usd_micros })
      end

      # One provider attempt inside a completion (a fallback shows as a second attempt).
      sig { params(provider: String, model: String, blk: Block).returns(T.untyped) }
      def self.attempt(provider, model, &blk)
        attributes = { "gen_ai.provider.name" => provider_name(provider), "gen_ai.request.model" => model }
        Telemetry.span("fleet.llm.attempt #{provider}/#{model}", attributes: attributes) { |span| blk.call(span) }
      end

      # One tool call executed by the sandbox (tool.invoke).
      sig { params(input: Contracts::ToolInvokeInput, blk: Block).returns(T.untyped) }
      def self.execute_tool(input, &blk)
        tool = input.tool
        attributes = { "gen_ai.operation.name" => "execute_tool", "gen_ai.tool.name" => tool.name,
                       "gen_ai.tool.call.id" => input.call.id, "fleet.tool.source" => tool.source,
                       "fleet.run_id" => input.run_id, "fleet.turn" => input.turn }
        Telemetry.span("execute_tool #{tool.name}", attributes: attributes) { |span| blk.call(span) }
      end

      # How a tool call ended: its status and, when a policy decided it, which and how.
      sig { params(span: Span, output: Contracts::ToolInvokeOutput).void }
      def self.tool_result(span, output)
        decision = output.decision
        span.set({ "fleet.tool.status" => output.status, "fleet.tool.duration_ms" => output.duration_ms,
                   "fleet.policy.action" => decision&.action, "fleet.policy.source" => decision&.source })
        span.error("tool #{output.status}") if FAILED.include?(output.status)
      end

      # One MCP `tools/call` request from the sandbox to a server.
      sig { params(server: String, tool: String, blk: Block).returns(T.untyped) }
      def self.mcp_call(server, tool, &blk)
        attributes = { "mcp.method.name" => "tools/call", "gen_ai.tool.name" => tool, "fleet.mcp.server" => server }
        Telemetry.span("tools/call #{tool}", kind: :client, attributes: attributes) { |span| blk.call(span) }
      end

      sig { params(provider: String).returns(String) }
      def self.provider_name(provider) = PROVIDERS.fetch(provider, provider)
    end
  end
end
