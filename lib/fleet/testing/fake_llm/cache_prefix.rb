# typed: strict
# frozen_string_literal: true

require "json"
require "sorbet-runtime"
require "fleet/testing/fake_llm/request_view"

module Fleet
  module Testing
    module FakeLLM
      # The cacheable prefix of a recorded request, in the order the provider reads it, so a
      # spec can check that consecutive requests share it byte for byte (design §11.2).
      #
      # `segments` are the request's units as canonical JSON with the cache markers taken
      # out: each tool, each system block, and each message block tagged with its role
      # (Anthropic and Converse, tools then system then messages) or each whole message
      # (OpenAI-compatible, tools then messages). `cached_length` is how many segments the
      # provider may serve from cache: up to the last marker (`cache_control` on a block,
      # or a Converse `cachePoint`), or for automatic prefix caching everything before the
      # trailing message.
      class CachePrefix
        extend T::Sig

        Block = T.type_alias { T::Hash[String, T.untyped] }

        sig { returns(T::Array[String]) }
        attr_reader :segments

        sig { returns(Integer) }
        attr_reader :cached_length

        sig { returns(Integer) }
        attr_reader :markers

        sig { params(view: RequestView).void }
        def initialize(view)
          @segments = T.let([], T::Array[String])
          @cached_length = T.let(0, Integer)
          @markers = T.let(0, Integer)
          read(view)
        end

        sig { returns(T::Array[String]) }
        def cached
          @segments.first(@cached_length)
        end

        # Whether this request starts with everything `previous` left in the cache.
        sig { params(previous: CachePrefix).returns(T::Boolean) }
        def extends?(previous)
          @segments.first(previous.cached_length) == previous.cached
        end

        private

        sig { params(view: RequestView).void }
        def read(view)
          case view.api
          when RequestView::OPENAI then read_openai(view.body)
          when RequestView::BEDROCK then read_converse(view.body)
          else read_anthropic(view.body)
          end
        end

        sig { params(body: Block).void }
        def read_anthropic(body)
          list(body["tools"]).each { |tool| add_marked(tool) }
          system = body["system"]
          system_blocks = system.is_a?(String) ? [{ "type" => "text", "text" => system }] : list(system)
          system_blocks.each { |block| add_marked(block) }
          list(body["messages"]).each do |message|
            RequestView.blocks(message).each { |block| add_marked(block, role: message["role"]) }
          end
        end

        sig { params(body: Block).void }
        def read_converse(body)
          tool_config = body["toolConfig"]
          list(tool_config.is_a?(Hash) ? tool_config["tools"] : nil).each { |tool| add_point(tool) }
          list(body["system"]).each { |block| add_point(block) }
          list(body["messages"]).each do |message|
            RequestView.blocks(message).each { |block| add_point(block, role: message["role"]) }
          end
        end

        sig { params(body: Block).void }
        def read_openai(body)
          list(body["tools"]).each { |tool| add(tool) }
          list(body["messages"]).each { |message| add(message) }
          @cached_length = [@segments.size - 1, 0].max
        end

        # A block that may carry `cache_control`: the marker covers the block itself.
        sig { params(block: Block, role: T.untyped).void }
        def add_marked(block, role: nil)
          add(block.except("cache_control"), role: role)
          return unless block.key?("cache_control")

          @markers += 1
          @cached_length = @segments.size
        end

        # A Converse entry: a `cachePoint` covers everything before it and is not content.
        sig { params(block: Block, role: T.untyped).void }
        def add_point(block, role: nil)
          return add(block, role: role) unless block.key?("cachePoint")

          @markers += 1
          @cached_length = @segments.size
        end

        sig { params(value: Block, role: T.untyped).void }
        def add(value, role: nil)
          @segments << JSON.generate(role.nil? ? value : { "role" => role, "block" => value })
        end

        sig { params(value: T.untyped).returns(T::Array[Block]) }
        def list(value)
          value.is_a?(Array) ? value.grep(Hash) : []
        end
      end
    end
  end
end
