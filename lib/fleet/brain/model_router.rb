# typed: strict
# frozen_string_literal: true

require "logger"
require "ruby_llm"
require "fleet/contracts"
require "fleet/model_config"
require "fleet/brain/prompt_layout"
require "fleet/brain/stream_listener"
require "fleet/telemetry/gen_ai"
require "fleet/brain/providers/bedrock"
require "fleet/brain/providers/anthropic"

module Fleet
  module Brain
    # Fleet-owned router in front of RubyLLM (design §11.2, §11.4): resolves platform
    # aliases from the model config to ordered `provider/model` candidates, refuses hosted
    # models absent from the refreshed registry, sends self-hosted OpenAI-compatible models
    # (Triton) through RubyLLM's OpenAI provider at their base URL, and tries fallbacks on
    # provider errors. The request is laid out per candidate, so cache breakpoints go only
    # to providers that take them. Completions go through the provider's raw `complete` so
    # tool calls come back unexecuted.
    #
    # Cache markers per candidate (design §11.2): `prompt_cache: breakpoints` gets
    # Anthropic `cache_control`; `cache_points` gets Bedrock Converse `cachePoint` blocks
    # when the registry prices cache reads for the model (the models Bedrock caches for),
    # with the tools checkpoint only for Claude; everything else gets the plain layout,
    # which providers with automatic prefix caching reuse.
    class ModelRouter
      extend T::Sig

      # A routing failure; `retryable` tells the activity whether Temporal should retry.
      class RoutingError < StandardError
        extend T::Sig

        sig { returns(T::Boolean) }
        attr_reader :retryable

        sig { params(message: String, retryable: T::Boolean).void }
        def initialize(message, retryable:)
          super(message)
          @retryable = retryable
        end
      end

      # The provider rejected the request as longer than the model's context. Not retried
      # here (the same transcript would fail again); the workflow compacts and retries.
      class ContextLengthError < RoutingError; end

      class Candidate < T::Struct
        const :provider, String
        const :model, String

        extend T::Sig

        sig { returns(String) }
        def to_s
          "#{provider}/#{model}"
        end
      end

      # A candidate resolved against the registry and a configured provider instance.
      class Resolved < T::Struct
        const :candidate, Candidate
        const :info, RubyLLM::Model::Info
        const :provider, RubyLLM::Provider
        const :settings, ModelConfig::Provider
      end

      # What the caller sends one candidate: the transcript laid out for it and its tools.
      # `tool_choice: :none` keeps the tool definitions (and so the cached prefix) while
      # asking for no calls. `cache_key` groups requests that share a prefix, for providers
      # that route on one (OpenAI's `prompt_cache_key`).
      class Request < T::Struct
        const :messages, T::Array[RubyLLM::Message]
        const :tools, T::Hash[Symbol, T.untyped]
        const :tool_choice, T.nilable(Symbol), default: nil
        const :cache_key, T.nilable(String), default: nil
      end

      class Result < T::Struct
        const :message, RubyLLM::Message
        const :provider, String
        const :model, String
        const :info, RubyLLM::Model::Info
        const :latency_ms, Integer
      end

      # Where each native provider's API takes the output-token cap; request params are
      # deep-merged into the provider payload. OpenAI-compatible servers take `max_tokens`.
      MAX_TOKENS_PATH = T.let(
        {
          "openai" => [:max_completion_tokens],
          "gemini" => %i[generationConfig maxOutputTokens],
          "vertexai" => %i[generationConfig maxOutputTokens],
          "bedrock" => %i[inferenceConfig maxTokens]
        }.freeze,
        T::Hash[String, T::Array[Symbol]]
      )

      # Fleet's own provider classes, used instead of RubyLLM's for these slugs.
      PROVIDER_CLASSES = T.let({ "bedrock" => Providers::Bedrock, "anthropic" => Providers::Anthropic }.freeze,
                               T::Hash[String, T.class_of(RubyLLM::Provider)])

      # Bedrock models that take a checkpoint after the tool definitions; Amazon Nova
      # caches the system prompt and messages only.
      CONVERSE_TOOL_CHECKPOINT = /(?:\A|\.)anthropic\.claude/

      # Self-hosted endpoints authenticate with mTLS rather than keys (design §11.4), but
      # RubyLLM's OpenAI provider refuses to start without one.
      UNUSED_API_KEY = "unused"

      TRANSIENT_ERRORS = T.let(
        [RubyLLM::RateLimitError, RubyLLM::ServerError, RubyLLM::ServiceUnavailableError, RubyLLM::OverloadedError,
         Faraday::ConnectionFailed, Faraday::TimeoutError, Timeout::Error, Errno::ECONNREFUSED,
         AwsCredentials::Error].freeze,
        T::Array[T.class_of(Exception)]
      )

      sig { returns(ModelConfig) }
      attr_reader :models

      sig do
        params(models: ModelConfig, config: T.untyped, env: T::Hash[String, T.nilable(String)], logger: Logger).void
      end
      def initialize(models: ModelConfig.default, config: RubyLLM.config, env: ENV.to_h,
                     logger: Logger.new(IO::NULL))
        @models = models
        @config = config
        @env = env
        @logger = logger
      end

      # Expands the spec's primary and fallbacks (aliases included) into candidates, in order.
      sig { params(spec: Contracts::ModelSpec).returns(T::Array[Candidate]) }
      def candidates(spec)
        [spec.primary, *spec.fallbacks].flat_map { |name| expand(name) }.uniq(&:to_s)
      end

      # Resolves a candidate against the model config and the registry. Hosted providers
      # must know the model; local RubyLLM providers may serve models the registry has never
      # seen; OpenAI-compatible endpoints serve the models the config declares for them.
      sig { params(candidate: Candidate).returns(Resolved) }
      def resolve(candidate)
        settings = @models.provider(candidate.provider)
        if settings.nil?
          raise RoutingError.new("provider #{candidate.provider.inspect} is not in the platform model config",
                                 retryable: false)
        end
        return resolve_openai_compatible(candidate, settings) if settings.openai_compatible?

        resolve_native(candidate, settings)
      end

      # One raw completion: the returned message carries tool calls for the workflow to
      # dispatch. `build` lays the request out for each candidate it tries, told which cache
      # markers that candidate takes. Provider errors move on to the next candidate;
      # request errors fail fast. With a `listener` the completion streams (where the
      # provider is configured to), with the same request, so cache markers are unchanged.
      sig do
        params(spec: Contracts::ModelSpec, listener: T.nilable(StreamListener),
               build: T.proc.params(markers: PromptLayout::Markers).returns(Request)).returns(Result)
      end
      def complete(spec:, listener: nil, &build)
        failures = T.let([], T::Array[String])
        candidates(spec).each do |candidate|
          resolved = resolve(candidate)
          request = build.call(markers_for(resolved))
          if request.tools.any? && !resolved.info.supports_functions?
            next failures << "#{candidate}: does not support tool calling"
          end

          begin
            return Telemetry::GenAi.attempt(candidate.provider, candidate.model) do
              attempt(resolved, request, spec.params, listener)
            end
          rescue *TRANSIENT_ERRORS => e
            failures << "#{candidate}: #{e.class}: #{e.message}"
            @logger.warn("model #{candidate} failed (#{e.class}); trying next candidate")
          end
        end
        raise RoutingError.new("all model candidates failed: #{failures.join('; ')}", retryable: true)
      end

      # The cache markers a resolved candidate takes.
      sig { params(resolved: Resolved).returns(PromptLayout::Markers) }
      def markers_for(resolved)
        case resolved.settings.prompt_cache
        when "breakpoints" then PromptLayout::Markers::CacheControl
        when "cache_points" then converse_markers(resolved.info)
        else PromptLayout::Markers::None
        end
      end

      private

      sig { params(info: RubyLLM::Model::Info).returns(PromptLayout::Markers) }
      def converse_markers(info)
        if info.cache_read_input_price_per_million.nil? then PromptLayout::Markers::None
        elsif info.id.to_s.match?(CONVERSE_TOOL_CHECKPOINT) then PromptLayout::Markers::CachePoint
        else PromptLayout::Markers::CachePointNoTools
        end
      end

      sig { params(name: String).returns(T::Array[Candidate]) }
      def expand(name)
        @models.expand(name).map do |entry|
          provider, model = entry.split("/", 2)
          if provider.nil? || model.nil? || model.empty?
            raise RoutingError.new("model #{entry.inspect} is neither a platform alias nor provider/model",
                                   retryable: false)
          end

          Candidate.new(provider: provider, model: model)
        end
      end

      sig { params(candidate: Candidate, settings: ModelConfig::Provider).returns(Resolved) }
      def resolve_native(candidate, settings)
        provider_class = PROVIDER_CLASSES[candidate.provider] || RubyLLM::Provider.providers[candidate.provider.to_sym]
        if provider_class.nil?
          raise RoutingError.new("unknown provider #{candidate.provider.inspect}",
                                 retryable: false)
        end

        if provider_class.local? || provider_class.assume_models_exist?
          info, provider = RubyLLM::Models.resolve(candidate.model, provider: candidate.provider, assume_exists: true,
                                                                    config: @config)
          return Resolved.new(candidate: candidate, info: info, provider: provider, settings: settings)
        end
        info = RubyLLM.models.find(candidate.model, candidate.provider)
        Resolved.new(candidate: candidate, info: info, provider: provider_class.new(@config), settings: settings)
      rescue RubyLLM::ModelNotFoundError => e
        raise RoutingError.new("#{candidate} is not in the refreshed model registry: #{e.message}", retryable: false)
      end

      # A self-hosted model gets registry-shaped metadata from its config entry and a RubyLLM
      # OpenAI provider pointed at the endpoint's base URL.
      sig { params(candidate: Candidate, settings: ModelConfig::Provider).returns(Resolved) }
      def resolve_openai_compatible(candidate, settings)
        declared = settings.models[candidate.model]
        if declared.nil?
          raise RoutingError.new("#{candidate} is not declared under providers.#{settings.name}.models",
                                 retryable: false)
        end

        info = RubyLLM::Model::Info.new(
          id: candidate.model, name: candidate.model, provider: "openai",
          context_window: declared.context_window, max_output_tokens: declared.max_output_tokens,
          capabilities: declared.tools ? %w[function_calling] : [],
          modalities: { input: %w[text], output: %w[text] }, metadata: { self_hosted: settings.name }
        )
        Resolved.new(candidate: candidate, info: info, provider: RubyLLM::Providers::OpenAI.new(compatible_config(settings)),
                     settings: settings)
      end

      sig { params(settings: ModelConfig::Provider).returns(T.untyped) }
      def compatible_config(settings)
        key_env = settings.api_key_env
        base_env = settings.base_url_env
        config = @config.dup
        config.openai_api_base = (base_env && @env[base_env]) || settings.base_url
        config.openai_api_key = (key_env && @env[key_env]) || UNUSED_API_KEY
        # vLLM and Triton's frontend expect the "system" role, not OpenAI's "developer".
        config.openai_use_system_role = true
        config
      end

      # Provider request params: the output-token cap, nested where the candidate's API
      # expects it, and OpenAI's prompt cache key.
      sig { params(resolved: Resolved, request: Request, max_tokens: Integer).returns(T::Hash[Symbol, T.untyped]) }
      def request_params(resolved, request, max_tokens)
        native = !resolved.settings.openai_compatible?
        path = native ? MAX_TOKENS_PATH.fetch(resolved.candidate.provider, [:max_tokens]) : [:max_tokens]
        params = T.cast(path.reverse.reduce(T.let(max_tokens, T.untyped)) { |inner, key| { key => inner } },
                        T::Hash[Symbol, T.untyped])
        key = request.cache_key
        params[:prompt_cache_key] = key if key && native && resolved.candidate.provider == "openai"
        params
      end

      sig do
        params(resolved: Resolved, request: Request, params: Contracts::ModelParams,
               listener: T.nilable(StreamListener), temperature: T.nilable(Float)).returns(Result)
      end
      def attempt(resolved, request, params, listener, temperature: params.temperature)
        call_provider(resolved, request, params, temperature, listener)
      rescue RubyLLM::BadRequestError => e
        # Newer models reject sampling parameters they no longer support; the agent's
        # preference is advisory, so retry once without it rather than fail the turn.
        if !temperature.nil? && e.message.match?(/temperature/i)
          @logger.info("#{resolved.candidate} rejected temperature; retrying without it")
          return attempt(resolved, request, params, listener, temperature: nil)
        end

        raise RoutingError.new("#{resolved.candidate}: #{e.class}: #{e.message}", retryable: false)
      rescue RubyLLM::ContextLengthExceededError => e
        raise ContextLengthError.new("#{resolved.candidate}: #{e.message}", retryable: false)
      rescue RubyLLM::Error => e
        raise e if TRANSIENT_ERRORS.any? { |klass| e.is_a?(klass) }

        raise RoutingError.new("#{resolved.candidate}: #{e.class}: #{e.message}", retryable: false)
      end

      sig do
        params(resolved: Resolved, request: Request, params: Contracts::ModelParams, temperature: T.nilable(Float),
               listener: T.nilable(StreamListener)).returns(Result)
      end
      def call_provider(resolved, request, params, temperature, listener)
        started = T.cast(Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond), Integer)
        args = provider_args(resolved, request, params, temperature)
        message = StreamListener.call(resolved.provider, request.messages, args, listener,
                                      stream: resolved.settings.stream, name: resolved.candidate.provider,
                                      model: resolved.info.id.to_s)
        latency = T.cast(Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond), Integer) - started
        Result.new(message: message, provider: resolved.candidate.provider, model: resolved.info.id.to_s,
                   info: resolved.info, latency_ms: latency)
      end

      # The keyword arguments of RubyLLM's raw `Provider#complete`.
      sig do
        params(resolved: Resolved, request: Request, params: Contracts::ModelParams, temperature: T.nilable(Float))
          .returns(T::Hash[Symbol, T.untyped])
      end
      def provider_args(resolved, request, params, temperature)
        choice = request.tool_choice
        { tools: request.tools, temperature: temperature, model: resolved.info,
          params: request_params(resolved, request, params.max_output_tokens), headers: {}, schema: nil,
          thinking: nil, tool_prefs: choice ? { choice: choice } : {} }
      end
    end
  end
end
