# typed: strict
# frozen_string_literal: true

require "ruby_llm"

module Fleet
  module Brain
    # Receives a completion's output as it streams (StreamWriter, design §17): `start`
    # before every provider call (a fallback or a retry within one completion starts
    # again), then the text as the model writes it. ModelRouter only streams to providers
    # configured `stream: true`; the others only get `start`.
    module StreamListener
      extend T::Sig
      extend T::Helpers

      interface!

      sig { abstract.params(provider: String, model: String).void }
      def start(provider:, model:); end

      sig { abstract.params(text: String).void }
      def delta(text); end

      # One provider call: announced to the listener, streamed to it when the provider is
      # configured to stream, otherwise the plain raw completion.
      sig do
        params(provider: RubyLLM::Provider, messages: T::Array[RubyLLM::Message], args: T::Hash[Symbol, T.untyped],
               listener: T.nilable(StreamListener), stream: T::Boolean, name: String, model: String)
          .returns(RubyLLM::Message)
      end
      def self.call(provider, messages, args, listener, stream:, name:, model:) # rubocop:disable Metrics/ParameterLists
        listener&.start(provider: name, model: model)
        return T.unsafe(provider).complete(messages, **args) unless listener && stream

        complete(provider, messages, args, listener, name: name, model: model)
      end

      # One streamed provider call. Text chunks go to the listener; tool-call and usage
      # chunks are only accumulated (RubyLLM assembles the final message, usage and cache
      # counts included, from every chunk). The request is the same as unstreamed, so the
      # cache markers are unchanged.
      #
      # A request the provider rejects (4xx) is asked again without streaming: RubyLLM 1.16
      # reads a streamed error body poorly (behind its retry middleware the message is
      # lost, so a context-length rejection would not be recognized), and the unstreamed
      # answer raises the exact error. Rejections are rare and cost no output tokens.
      sig do
        params(provider: RubyLLM::Provider, messages: T::Array[RubyLLM::Message], args: T::Hash[Symbol, T.untyped],
               listener: StreamListener, name: String, model: String).returns(RubyLLM::Message)
      end
      def self.complete(provider, messages, args, listener, name:, model:) # rubocop:disable Metrics/ParameterLists
        T.unsafe(provider).complete(messages, **args) do |chunk|
          content = chunk.content
          listener.delta(content) if content.is_a?(String) && !content.empty?
        end
      rescue RubyLLM::BadRequestError
        listener.start(provider: name, model: model)
        T.unsafe(provider).complete(messages, **args)
      end
    end
  end
end
