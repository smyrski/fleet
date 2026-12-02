# typed: strict
# frozen_string_literal: true

require "fileutils"
require "json"
require "net/http"
require "uri"
require "yaml"
require "sorbet-runtime"
require "stringio"
require "fleet/controller/deployer"
require "fleet/dev/config"

module Fleet
  module Dev
    # What a fresh local fleet needs before anyone triggers a run (`bin/rails dev:seed`,
    # run by `bin/dev up` and `bin/dev seed`): the example queue on ElasticMQ, the example
    # agents deployed into the registry as the controller deploys them on merge, and with
    # the fake LLM, its scenario reloaded so edits to deploy/dev/fake_llm.yaml apply. Safe
    # to run again: an unchanged agent redeploys as the same version.
    class Seed
      extend T::Sig

      # name => directory under the checkout. `hello` is deployed from a copy whose queue
      # trigger points at this project's ElasticMQ port.
      AGENTS = T.let({ "hello" => "examples/hello", "k8s-alert-triage" => "examples/k8s-alert-triage" }.freeze,
                     T::Hash[String, String])
      FAKE_LLM_SCRIPT = "deploy/dev/fake_llm.yaml"

      Queues = T.type_alias { T.proc.params(name: String).void }
      Http = T.type_alias { T.proc.params(url: String, body: String).returns(Integer) }

      PUT_JSON = T.let(lambda do |url, body|
        uri = URI(url)
        request = Net::HTTP::Put.new(uri, "Content-Type" => "application/json")
        request.body = body
        Net::HTTP.start(T.must(uri.host), uri.port, read_timeout: 10) { |h| h.request(request) }.code.to_i
      end, Http)

      sig do
        params(config: Config, store: Registry::Store, out: T.any(IO, StringIO), create_queue: T.nilable(Queues),
               put: Http).void
      end
      def initialize(config, store:, out: $stdout, create_queue: nil, put: PUT_JSON)
        @config = config
        @store = store
        @out = out
        @create_queue = T.let(create_queue || sqs_queues, Queues)
        @put = put
      end

      sig { returns(T::Array[Registry::AgentVersionRecord]) }
      def run
        @create_queue.call(Config::QUEUE)
        @out.puts("queue     #{@config.queue_url}")
        load_fake_llm if @config.fake_llm?
        deployer = Controller::Deployer.new(store: @store, out_dir: @config.bundle_root, actor: "bin/dev")
        AGENTS.map do |name, dir|
          record = deployer.deploy(name == "hello" ? hello : File.join(@config.root, dir))
          @out.puts("deployed  #{record.team}/#{record.name} #{record.bundle_hash[0, 19]}")
          record
        end
      end

      private

      # A copy of examples/hello with its queue trigger on this project's ElasticMQ.
      sig { returns(String) }
      def hello
        dir = File.join(@config.agents_dir, "hello")
        FileUtils.rm_rf(dir)
        FileUtils.mkdir_p(@config.agents_dir)
        FileUtils.cp_r(File.join(@config.root, T.must(AGENTS["hello"])), dir)
        path = File.join(dir, "agent.yaml")
        yaml = YAML.safe_load_file(path)
        yaml.dig("spec", "triggers").each { |t| t["queue"] = @config.queue_url if t["type"] == "queue" }
        File.write(path, YAML.dump(yaml))
        dir
      end

      sig { void }
      def load_fake_llm
        script = YAML.safe_load_file(File.join(@config.root, FAKE_LLM_SCRIPT))
        status = @put.call("#{@config.url('fake_llm')}/_fake/script", JSON.generate(script))
        raise Error, "the fake LLM refused #{FAKE_LLM_SCRIPT} (HTTP #{status})" unless status == 200

        @out.puts("fake LLM  #{FAKE_LLM_SCRIPT}")
      end

      # Creates the queue on ElasticMQ (idempotent), which checks no signature.
      sig { returns(Queues) }
      def sqs_queues
        lambda do |name|
          require "aws-sdk-sqs"
          Aws::SQS::Client.new(region: "us-east-1", endpoint: @config.url("sqs"),
                               credentials: Aws::Credentials.new("fleet-dev", "fleet-dev"))
                          .create_queue(queue_name: name)
        end
      end
    end
  end
end
