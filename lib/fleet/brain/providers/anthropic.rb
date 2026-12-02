# typed: strict
# frozen_string_literal: true

require "json"
require "ruby_llm"

module Fleet
  module Brain
    module Providers
      # RubyLLM's Anthropic provider with one fix for streamed requests: a non-200 answer
      # (a 400 invalid request, a 413, a context-length rejection) is classified by its HTTP
      # status. RubyLLM 1.16 runs such a body through the in-stream error mapping, which
      # turns every type but `overloaded_error` into a 500, so a request error would look
      # transient and be retried on every fallback. In-stream `error` events (status 200)
      # keep RubyLLM's mapping. The class keeps the name, so the slug and config are RubyLLM's.
      class Anthropic < RubyLLM::Providers::Anthropic
        extend T::Sig

        private

        sig { params(chunk: String, buffer: String, env: T.untyped).returns(T.untyped) }
        def handle_failed_response(chunk, buffer, env)
          buffer << chunk
          body = JSON.parse(buffer)
          RubyLLM::ErrorMiddleware.parse_error(provider: self, response: env.merge(body: body, status: env.status))
        rescue JSON::ParserError
          nil # more of the body is coming
        end
      end
    end
  end
end
