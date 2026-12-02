# typed: strict
# frozen_string_literal: true

require "ruby_llm"
require "fleet/contracts"
require "fleet/registry/records"
require "fleet/workflows/token_estimate"

module Fleet
  module Brain
    # A tool definition as RubyLLM providers consume it (`name`, `description`,
    # `params_schema`, `parameters`, `provider_params`) without an executable Tool class:
    # the workflow dispatches tool calls, the brain never runs them.
    class ToolDeclaration
      extend T::Sig

      sig { returns(String) }
      attr_reader :name

      sig { returns(String) }
      attr_reader :description

      sig { returns(T::Hash[String, T.untyped]) }
      attr_reader :params_schema

      sig { returns(T::Hash[Symbol, T.untyped]) }
      attr_reader :provider_params

      sig do
        params(schema: Contracts::ToolSchema, provider_params: T::Hash[Symbol, T.untyped], cache_point: T::Boolean)
          .void
      end
      def initialize(schema, provider_params: {}, cache_point: false)
        @name = T.let(schema.name, String)
        @description = T.let(schema.description, String)
        @params_schema = T.let(schema.input_schema, T::Hash[String, T.untyped])
        @provider_params = provider_params
        @cache_point = cache_point
      end

      sig { returns(T::Hash[Symbol, T.untyped]) }
      def parameters
        {}
      end

      # Whether a Bedrock Converse `cachePoint` follows this tool (Providers::Bedrock).
      sig { returns(T::Boolean) }
      def cache_point?
        @cache_point
      end
    end

    # Lays a request out so the stable prefix caches (design §11.2): system prompt, then
    # the tools in a fixed order, then the transcript, then a small trailing user message
    # with the volatile per-call context. Where the cache markers go depends on the
    # provider (`Markers`):
    #
    # - `CacheControl` (Anthropic Messages): `cache_control` on the system block, the last
    #   tool, the previous request's last message and the last transcript message: four
    #   breakpoints, Anthropic's maximum.
    # - `CachePoint` (Bedrock Converse): `cachePoint` blocks at the same four places. The
    #   tools checkpoint is a `cachePoint` entry after the last tool, which
    #   Providers::Bedrock appends; a transcript checkpoint is a user message holding just
    #   the block, which that provider folds into the preceding user turn.
    # - `CachePointNoTools`: CachePoint without the tools checkpoint, for Converse models
    #   that cache the system prompt and messages only (Amazon Nova).
    # - `None` (OpenAI, Gemini, Triton): no markers. Those providers cache the longest
    #   shared prefix by themselves, so the stable layout is what makes them hit.
    #
    # The previous request's last message keeps a marker so a turn that appends many
    # blocks (parallel tool calls) still reads what the turn before wrote, whatever the
    # provider's look-back window. A row renders the same whether or not it carries a
    # marker, so consecutive requests differ only in where the markers sit.
    class PromptLayout
      extend T::Sig

      # The cache marker style a provider takes (chosen per candidate by ModelRouter).
      class Markers < T::Enum
        enums do
          CacheControl = new("cache_control")
          CachePoint = new("cache_point")
          CachePointNoTools = new("cache_point_no_tools")
          None = new("none")
        end
      end

      CACHE_CONTROL = T.let({ type: "ephemeral" }.freeze, T::Hash[Symbol, String])
      CACHE_POINT = T.let({ cachePoint: { type: "default" }.freeze }.freeze, T::Hash[Symbol, T::Hash[Symbol, String]])
      ROLES_WITH_BREAKPOINT = %w[user tool].freeze

      sig { params(markers: Markers).void }
      def initialize(markers: Markers::None)
        @markers = markers
      end

      # The cheap pre-call estimate (design §11.3): characters over four for every row plus
      # the tool definitions. The loop keeps the same arithmetic as a running total.
      sig do
        params(messages: T::Array[Registry::MessageRecord], tools: T::Array[Contracts::ToolSchema]).returns(Integer)
      end
      def self.estimate_tokens(messages, tools: [])
        estimate = Workflows::TokenEstimate
        messages.sum { |row| estimate.text(row.content) + estimate.calls(row.tool_calls) } + estimate.tools(tools)
      end

      # Tool declarations in catalog order; the last one carries the tools checkpoint.
      sig { params(schemas: T::Array[Contracts::ToolSchema]).returns(T::Hash[Symbol, ToolDeclaration]) }
      def tools(schemas)
        declarations = schemas.each_with_index.map do |schema, index|
          last = index == schemas.size - 1
          params = cache_control? && last ? { cache_control: CACHE_CONTROL } : {}
          ToolDeclaration.new(schema, provider_params: params, cache_point: last && @markers == Markers::CachePoint)
        end
        declarations.to_h { |d| [d.name.to_sym, d] }
      end

      sig { params(messages: T::Array[Registry::MessageRecord], trailer: String).returns(T::Array[RubyLLM::Message]) }
      def messages(messages, trailer:)
        system_rows, turns = messages.partition { |m| m.role == "system" }
        out = system_rows.map { |row| system_message(row.content) }
        marked = breakpoints(turns)
        turns.each_with_index do |row, index|
          breakpoint = marked.include?(index)
          out << convert(row, breakpoint: breakpoint)
          out << RubyLLM::Message.new(role: :user, content: raw([CACHE_POINT])) if breakpoint && cache_point?
        end
        out << RubyLLM::Message.new(role: :user, content: trailer)
      end

      private

      sig { returns(T::Boolean) }
      def cache_control?
        @markers == Markers::CacheControl
      end

      sig { returns(T::Boolean) }
      def cache_point?
        @markers == Markers::CachePoint || @markers == Markers::CachePointNoTools
      end

      # Indexes of the rows that end a cached prefix: the last row, and the last row before
      # the latest assistant message (where the previous request's transcript ended). Only
      # user and tool rows take a marker, and none do without a cache style.
      sig { params(turns: T::Array[Registry::MessageRecord]).returns(T::Array[Integer]) }
      def breakpoints(turns)
        return [] if @markers == Markers::None

        last_assistant = turns.rindex { |row| row.role == "assistant" }
        candidates = [turns.size - 1]
        candidates << (last_assistant - 1) if last_assistant
        candidates.select { |i| i >= 0 && ROLES_WITH_BREAKPOINT.include?(T.must(turns[i]).role) }
      end

      sig { params(text: String).returns(RubyLLM::Message) }
      def system_message(text)
        content = if cache_control? then raw([text_block(text, cache: true)])
                  elsif cache_point? then raw([{ text: text }, CACHE_POINT])
                  else text
                  end
        RubyLLM::Message.new(role: :system, content: content)
      end

      sig { params(row: Registry::MessageRecord, breakpoint: T::Boolean).returns(RubyLLM::Message) }
      def convert(row, breakpoint:)
        case row.role
        when "assistant" then assistant(row)
        when "tool" then tool_result(row, breakpoint: breakpoint)
        else user(row, breakpoint: breakpoint)
        end
      end

      sig { params(row: Registry::MessageRecord).returns(RubyLLM::Message) }
      def assistant(row)
        calls = row.tool_calls.to_h { |c| [c.id, RubyLLM::ToolCall.new(id: c.id, name: c.name, arguments: c.arguments)] }
        RubyLLM::Message.new(role: :assistant, content: row.content, tool_calls: calls.empty? ? nil : calls)
      end

      # With cache_control every user row is a text block, marked or not, so a row's bytes
      # stay the same when its marker moves on.
      sig { params(row: Registry::MessageRecord, breakpoint: T::Boolean).returns(RubyLLM::Message) }
      def user(row, breakpoint:)
        content = cache_control? ? raw([text_block(row.content, cache: breakpoint)]) : row.content
        RubyLLM::Message.new(role: :user, content: content)
      end

      sig { params(row: Registry::MessageRecord, breakpoint: T::Boolean).returns(RubyLLM::Message) }
      def tool_result(row, breakpoint:)
        text = row.content.empty? ? "(no output)" : row.content
        content = if cache_control?
                    block = { type: "tool_result", tool_use_id: row.tool_call_id, content: [text_block(text)] }
                    block[:cache_control] = CACHE_CONTROL if breakpoint
                    raw([block])
                  else
                    text
                  end
        RubyLLM::Message.new(role: :tool, content: content, tool_call_id: row.tool_call_id)
      end

      sig { params(text: String, cache: T::Boolean).returns(T::Hash[Symbol, T.untyped]) }
      def text_block(text, cache: false)
        block = { type: "text", text: text }
        block[:cache_control] = CACHE_CONTROL if cache
        block
      end

      sig { params(blocks: T::Array[T::Hash[Symbol, T.untyped]]).returns(RubyLLM::Content::Raw) }
      def raw(blocks)
        RubyLLM::Content::Raw.new(blocks)
      end
    end
  end
end
