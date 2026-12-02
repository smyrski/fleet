# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "yaml"

module Fleet
  # Platform model configuration (design §11.2, §11.4, §13): aliases with their fallback
  # chains, the providers the router may use (native RubyLLM providers and self-hosted
  # OpenAI-compatible endpoints such as Triton), and the platform price table. The brain's
  # router and `fleet validate` read the same file, so an alias the validator accepts is one
  # the router can expand. See model_config.yaml for the format.
  class ModelConfig
    extend T::Sig

    class Error < StandardError; end

    DEFAULT_PATH = T.let(File.expand_path("model_config.yaml", __dir__), String)
    KINDS = %w[native openai_compatible].freeze
    # How a provider caches prompts (design §11.2): `breakpoints` takes Anthropic
    # cache_control markers, `cache_points` takes Bedrock Converse cachePoint blocks,
    # `automatic` caches the shared prefix by itself, `none` does not cache.
    PROMPT_CACHE_MODES = %w[breakpoints cache_points automatic none].freeze
    RATE_FIELDS = %w[input output cached_input cache_creation].freeze

    # Hosted models known not to chat with tools; self-hosted models declare `tools` instead.
    NON_TOOL_MODEL_PATTERNS = T.let([/embed/i, /whisper/i, /\btts\b/i, /dall-e/i, /o1-mini/i].freeze,
                                    T::Array[Regexp])

    # Micro-USD per million tokens, so a call's cost is integer arithmetic end to end.
    class Rates < T::Struct
      extend T::Sig

      const :input, Integer
      const :output, Integer
      const :cached_input, Integer
      const :cache_creation, Integer

      # Fills unpublished cache rates from the input rate: reads at a tenth, writes at 1.25x.
      sig do
        params(input: Integer, output: Integer, cached_input: T.nilable(Integer),
               cache_creation: T.nilable(Integer)).returns(Rates)
      end
      def self.derive(input:, output:, cached_input: nil, cache_creation: nil)
        new(input: input, output: output, cached_input: cached_input || (input / 10),
            cache_creation: cache_creation || (input * 5 / 4))
      end
    end

    # A model served by a self-hosted endpoint, with the metadata a registry would carry.
    class SelfHostedModel < T::Struct
      const :context_window, Integer
      const :max_output_tokens, Integer
      const :tools, T::Boolean
    end

    class Provider < T::Struct
      extend T::Sig

      const :name, String
      const :kind, String
      const :prompt_cache, String
      const :base_url, T.nilable(String), default: nil
      # Environment variables that, when set in the brain's environment, supply the key and
      # override base_url (a proxy, or a fake provider in end-to-end tests).
      const :api_key_env, T.nilable(String), default: nil
      const :base_url_env, T.nilable(String), default: nil
      const :models, T::Hash[String, SelfHostedModel], default: {}
      # Stream completions so the run page shows the text as the model writes it (design
      # §17). On by default; `stream: false` for an endpoint whose streaming is broken.
      const :stream, T::Boolean, default: true

      sig { returns(T::Boolean) }
      def openai_compatible?
        kind == "openai_compatible"
      end
    end

    sig { returns(T::Hash[String, T::Array[String]]) }
    attr_reader :aliases

    sig { returns(T::Hash[String, Provider]) }
    attr_reader :providers

    sig { returns(T::Hash[String, Rates]) }
    attr_reader :prices

    # The platform file, or the one FLEET_MODEL_CONFIG points at.
    sig { params(env: T::Hash[String, T.nilable(String)]).returns(ModelConfig) }
    def self.default(env: ENV.to_h)
      load(env["FLEET_MODEL_CONFIG"] || DEFAULT_PATH)
    end

    sig { params(path: String).returns(ModelConfig) }
    def self.load(path)
      from_hash(YAML.safe_load_file(path), source: path)
    rescue Errno::ENOENT, Psych::SyntaxError => e
      raise Error, "model config #{path}: #{e.message}"
    end

    sig { params(data: T.untyped, source: String).returns(ModelConfig) }
    def self.from_hash(data, source: "model config")
      data = expect(data, Hash, source)
      aliases = expect(data.fetch("aliases", {}), Hash, "#{source}: aliases").to_h do |name, targets|
        targets = expect(targets, Array, "#{source}: aliases.#{name}")
        raise Error, "#{source}: aliases.#{name} is empty" if targets.empty?

        [name.to_s, targets.map { |t| expect(t, String, "#{source}: aliases.#{name}") }]
      end
      providers = expect(data.fetch("providers", {}), Hash, "#{source}: providers").to_h do |name, entry|
        [name.to_s, parse_provider(name.to_s, entry, "#{source}: providers.#{name}")]
      end
      prices = expect(data.fetch("prices", {}), Hash, "#{source}: prices").to_h do |key, entry|
        [key.to_s, parse_rates(entry, "#{source}: prices.#{key}")]
      end
      new(aliases: aliases, providers: providers, prices: prices).tap { |config| config.check!(source) }
    end

    sig { params(name: String, entry: T.untyped, where: String).returns(Provider) }
    def self.parse_provider(name, entry, where)
      entry = expect(entry, Hash, where)
      kind = expect(entry["kind"], String, "#{where}.kind")
      cache = expect(entry.fetch("prompt_cache", "none"), String, "#{where}.prompt_cache")
      raise Error, "#{where}.kind must be one of #{KINDS.join(', ')}" unless KINDS.include?(kind)
      raise Error, "#{where}.prompt_cache must be one of #{PROMPT_CACHE_MODES.join(', ')}" unless
        PROMPT_CACHE_MODES.include?(cache)

      models = expect(entry.fetch("models", {}), Hash, "#{where}.models").to_h do |model, meta|
        [model.to_s, parse_model(meta, "#{where}.models.#{model}")]
      end
      base_url = entry["base_url"]
      if kind == "openai_compatible"
        expect(base_url, String, "#{where}.base_url")
      elsif !models.empty? || base_url
        raise Error, "#{where}: only openai_compatible providers declare base_url and models"
      end
      Provider.new(name: name, kind: kind, prompt_cache: cache, base_url: base_url,
                   api_key_env: entry["api_key_env"]&.to_s, base_url_env: entry["base_url_env"]&.to_s, models: models,
                   stream: parse_stream(entry, where))
    end

    sig { params(entry: T::Hash[String, T.untyped], where: String).returns(T::Boolean) }
    def self.parse_stream(entry, where)
      stream = entry.fetch("stream", true)
      raise Error, "#{where}.stream must be true or false" unless [true, false].include?(stream)

      stream
    end

    sig { params(meta: T.untyped, where: String).returns(SelfHostedModel) }
    def self.parse_model(meta, where)
      meta = expect(meta, Hash, where)
      tools = meta["tools"]
      raise Error, "#{where}.tools must be true or false" unless [true, false].include?(tools)

      SelfHostedModel.new(context_window: expect(meta["context_window"], Integer, "#{where}.context_window"),
                          max_output_tokens: expect(meta["max_output_tokens"], Integer, "#{where}.max_output_tokens"),
                          tools: tools)
    end

    sig { params(entry: T.untyped, where: String).returns(Rates) }
    def self.parse_rates(entry, where)
      entry = expect(entry, Hash, where)
      unknown = entry.keys.map(&:to_s) - RATE_FIELDS
      raise Error, "#{where}: unknown rate #{unknown.join(', ')}" unless unknown.empty?

      values = entry.to_h do |field, value|
        value = expect(value, Integer, "#{where}.#{field}")
        raise Error, "#{where}.#{field} must not be negative" if value.negative?

        [field.to_sym, value]
      end
      Rates.derive(input: expect(values[:input], Integer, "#{where}.input"),
                   output: expect(values[:output], Integer, "#{where}.output"),
                   cached_input: values[:cached_input], cache_creation: values[:cache_creation])
    end

    sig do
      type_parameters(:T).params(value: T.untyped, klass: T::Class[T.type_parameter(:T)], where: String)
                         .returns(T.type_parameter(:T))
    end
    def self.expect(value, klass, where)
      return value if value.is_a?(klass)

      raise Error, "#{where} must be of type #{klass.name}, got #{value.inspect}"
    end
    private_class_method :parse_provider, :parse_stream, :parse_model, :parse_rates, :expect

    sig do
      params(aliases: T::Hash[String, T::Array[String]], providers: T::Hash[String, Provider],
             prices: T::Hash[String, Rates]).void
    end
    def initialize(aliases: {}, providers: {}, prices: {})
      @aliases = aliases
      @providers = providers
      @prices = prices
    end

    sig { params(name: String).returns(T.nilable(Provider)) }
    def provider(name)
      @providers[name]
    end

    # Expands aliases (recursively, in order) to `provider/model` names; anything that is
    # not an alias is returned as written for the caller to parse.
    sig { params(name: String).returns(T::Array[String]) }
    def expand(name)
      targets = @aliases[name]
      targets ? targets.flat_map { |t| expand(t) } : [name]
    end

    # True when every model the name can route to chats with tools: an alias needs all of
    # its entries to qualify, since any of them may serve a tool-using turn.
    sig { params(name: String).returns(T::Boolean) }
    def supports_tools?(name)
      expand(name).all? do |entry|
        provider_name, model = entry.split("/", 2)
        provider = @providers[provider_name.to_s]
        next false if provider.nil? || model.nil? || model.empty?
        next provider.models[model]&.tools == true if provider.openai_compatible?

        NON_TOOL_MODEL_PATTERNS.none? { |re| model.match?(re) }
      end
    end

    # The platform price for a model, or nil when the table does not list it.
    sig { params(provider: String, model: String).returns(T.nilable(Rates)) }
    def rates(provider, model)
      @prices["#{provider}/#{model}"]
    end

    # Load-time checks: alias entries name configured providers, and no alias refers to itself.
    sig { params(source: String).void }
    def check!(source)
      @aliases.each do |name, targets|
        check_cycle(name, [])
        targets.each do |target|
          next if @aliases.key?(target)

          provider_name, model = target.split("/", 2)
          next if @providers.key?(provider_name.to_s) && !model.to_s.empty?

          raise Error, "#{source}: aliases.#{name} entry #{target.inspect} is not an alias or a configured " \
                       "provider/model"
        end
      end
    end

    private

    sig { params(name: String, path: T::Array[String]).void }
    def check_cycle(name, path)
      raise Error, "alias cycle: #{[*path, name].join(' -> ')}" if path.include?(name)

      @aliases.fetch(name, []).each { |target| check_cycle(target, [*path, name]) }
    end
  end
end
