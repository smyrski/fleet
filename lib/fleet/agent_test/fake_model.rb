# typed: strict
# frozen_string_literal: true

require "json"
require "logger"
require "net/http"
require "rackup/handler/webrick"
require "ruby_llm"
require "sorbet-runtime"
require "webrick"
require "fleet/contracts"
require "fleet/model_config"
require "fleet/brain/model_router"
require "fleet/testing/fake_llm"

module Fleet
  module AgentTest
    # The model side of `fleet test`: the scripted provider from the end-to-end harness
    # (Fleet::Testing::FakeLLM, docs/e2e.md) answering the real brain's llm.complete. A case's
    # `model:` turns are a FakeLLM script, so one format describes a scripted turn everywhere.
    #
    # The fake runs in this process on an ephemeral port (`FakeModel.start`) or is an
    # already-running server (`FakeModel.remote`, as in the compose stack), loaded over its
    # control API.
    class FakeModel
      extend T::Sig

      class Error < StandardError; end

      API_KEY = "fleet-test"
      CONTEXT_WINDOW = 200_000

      sig { returns(String) }
      attr_reader :url

      # Serves a FakeLLM app on 127.0.0.1 with an ephemeral port until `stop`.
      sig { returns(FakeModel) }
      def self.start
        app = Testing::FakeLLM::App.new
        server = WEBrick::HTTPServer.new(BindAddress: "127.0.0.1", Port: 0, Logger: WEBrick::Log.new(IO::NULL),
                                         AccessLog: [])
        server.mount("/", Rackup::Handler::WEBrick, app)
        Thread.new { server.start }
        new(url: "http://127.0.0.1:#{server.config[:Port]}", app: app, server: server)
      end

      sig { params(url: String).returns(FakeModel) }
      def self.remote(url)
        new(url: url.chomp("/"))
      end

      sig do
        params(url: String, app: T.nilable(Testing::FakeLLM::App), server: T.nilable(WEBrick::HTTPServer)).void
      end
      def initialize(url:, app: nil, server: nil)
        @url = url
        @app = app
        @server = server
      end

      # Replaces the fake's script; this also clears its request log.
      sig { params(script: Testing::FakeLLM::Script).void }
      def load(script)
        app = @app
        return app.load(script) if app

        uri = URI("#{@url}/_fake/script")
        response = Net::HTTP.start(uri.host, uri.port) do |http|
          http.put(uri.path, JSON.generate(script.serialize), "content-type" => "application/json")
        end
        raise Error, "fake LLM at #{@url} refused the script: #{response.body}" unless response.code == "200"
      end

      # Every model call since the last load, oldest first, as the fake logged it.
      sig { returns(T::Array[T::Hash[String, T.untyped]]) }
      def requests
        app = @app
        return app.requests if app

        JSON.parse(Net::HTTP.get(URI("#{@url}/_fake/requests"))).fetch("requests")
      end

      sig { void }
      def stop
        @server&.shutdown
      end

      # Points RubyLLM's providers at the fake for the block and yields a router for the
      # plan's model. Hosted models the offline registry does not know (new aliases ship
      # before RubyLLM's bundled registry catches up) are added as stand-ins for the block,
      # priced from the platform model config. Both are restored afterwards.
      sig do
        type_parameters(:R)
          .params(plan: Contracts::RunPlan, models: ModelConfig,
                  blk: T.proc.params(router: Brain::ModelRouter).returns(T.type_parameter(:R)))
          .returns(T.type_parameter(:R))
      end
      def route(plan, models: ModelConfig.default, &blk)
        config = RubyLLM.config
        saved = %i[anthropic_api_key anthropic_api_base openai_api_key openai_api_base].to_h do |key|
          [key, config.public_send(key)]
        end
        stand_ins = T.let([], T::Array[RubyLLM::Model::Info])
        begin
          RubyLLM.configure do |c|
            c.anthropic_api_key = API_KEY
            c.anthropic_api_base = @url
            c.openai_api_key = API_KEY
            c.openai_api_base = "#{@url}/v1"
          end
          router = Brain::ModelRouter.new(models: models, config: config)
          stand_ins = add_stand_ins(router, plan)
          blk.call(router)
        ensure
          stand_ins.each { |info| RubyLLM.models.all.delete(info) }
          saved.each { |key, value| config.public_send(:"#{key}=", value) }
        end
      end

      private

      sig { params(router: Brain::ModelRouter, plan: Contracts::RunPlan).returns(T::Array[RubyLLM::Model::Info]) }
      def add_stand_ins(router, plan)
        router.candidates(plan.model).filter_map do |candidate|
          settings = router.models.provider(candidate.provider)
          next nil if settings.nil? || settings.openai_compatible? || known?(candidate)

          info = RubyLLM::Model::Info.new(
            id: candidate.model, name: candidate.model, provider: candidate.provider,
            context_window: CONTEXT_WINDOW, max_output_tokens: plan.model.params.max_output_tokens,
            capabilities: %w[function_calling], modalities: { input: %w[text], output: %w[text] }
          )
          RubyLLM.models.all << info
          info
        end
      end

      sig { params(candidate: Brain::ModelRouter::Candidate).returns(T::Boolean) }
      def known?(candidate)
        RubyLLM.models.find(candidate.model, candidate.provider)
        true
      rescue RubyLLM::ModelNotFoundError
        false
      end
    end
  end
end
