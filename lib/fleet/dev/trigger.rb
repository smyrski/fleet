# typed: strict
# frozen_string_literal: true

require "json"
require "net/http"
require "securerandom"
require "uri"
require "sorbet-runtime"
require "stringio"
require "fleet/dev/config"
require "fleet/dev/secrets"

module Fleet
  module Dev
    # `bin/dev trigger`: starts a run of an example agent the way its trigger would, through
    # the local gateway (or the local queue), and prints where to watch it.
    class Trigger
      extend T::Sig

      ALERT_FIXTURE = "examples/k8s-alert-triage/tests/fixtures/alert_checkout_oom.json"

      Post = T.type_alias do
        T.proc.params(url: String, token: String, body: String).returns([Integer, String])
      end
      SendMessage = T.type_alias { T.proc.params(queue_url: String, body: String).void }

      POST = T.let(lambda do |url, token, body|
        uri = URI(url)
        request = Net::HTTP::Post.new(uri, "Content-Type" => "application/json", "Authorization" => "Bearer #{token}")
        request.body = body
        response = Net::HTTP.start(T.must(uri.host), uri.port, read_timeout: 30) { |h| h.request(request) }
        [response.code.to_i, response.body.to_s]
      end, Post)

      sig do
        params(config: Config, secrets: Secrets, out: T.any(IO, StringIO), post: Post,
               send_message: T.nilable(SendMessage)).void
      end
      def initialize(config, secrets, out: $stdout, post: POST, send_message: nil)
        @config = config
        @secrets = secrets
        @out = out
        @post = post
        @send_message = T.let(send_message || sqs_sender, SendMessage)
      end

      # `kind` is hello, alert or sqs; `arg` is the JSON input (hello) or message body (sqs).
      sig { params(kind: T.nilable(String), arg: T.nilable(String)).returns(Integer) }
      def run(kind, arg)
        case kind
        when "hello" then hello(json(arg || '{"name":"world"}'))
        when "alert" then alert
        when "sqs" then sqs(arg || JSON.generate("id" => SecureRandom.hex(4), "name" => "queue"))
        else raise Error, "usage: bin/dev trigger hello [JSON input] | alert | sqs [JSON body]"
        end
      end

      private

      sig { params(input: T.untyped).returns(Integer) }
      def hello(input)
        raise Error, "the hello input must be a JSON object" unless input.is_a?(Hash)

        body = { "team" => "demo", "agent" => "hello", "input" => input }
        report(*@post.call("#{@config.gateway_url}/api/runs", @secrets.webhook("api"), JSON.generate(body)))
      end

      # The triage example's test alert with a fresh fingerprint, so every call is a new event.
      sig { returns(Integer) }
      def alert
        payload = JSON.parse(File.read(File.join(@config.root, ALERT_FIXTURE)))
        payload.fetch("alerts").each { |a| a["fingerprint"] = "dev-#{SecureRandom.hex(6)}" }
        url = "#{@config.gateway_url}/webhooks/alertmanager/payments/k8s-alert-triage"
        report(*@post.call(url, @secrets.webhook("alertmanager"), JSON.generate(payload)))
      end

      sig { params(body: String).returns(Integer) }
      def sqs(body)
        json(body)
        @send_message.call(@config.queue_url, body)
        @out.puts("sent to #{@config.queue_url}: #{body}")
        @out.puts("the control worker picks it up within a few seconds; watch #{@config.gateway_url}/ui/runs")
        0
      end

      sig { params(status: Integer, body: String).returns(Integer) }
      def report(status, body)
        @out.puts("HTTP #{status} #{body}")
        run_ids(body).each { |id| @out.puts("run #{id}: #{@config.gateway_url}/ui/runs/#{id}") }
        status.between?(200, 299) ? 0 : 1
      end

      sig { params(body: String).returns(T::Array[String]) }
      def run_ids(body)
        parsed = JSON.parse(body)
        list = parsed.is_a?(Hash) ? [parsed, *Array(parsed["results"])] : []
        list.filter_map { |entry| entry["run_id"] if entry.is_a?(Hash) && entry["run_id"].is_a?(String) }
      rescue JSON::ParserError
        []
      end

      sig { params(text: String).returns(T.untyped) }
      def json(text)
        JSON.parse(text)
      rescue JSON::ParserError => e
        raise Error, "not valid JSON: #{e.message}"
      end

      sig { returns(SendMessage) }
      def sqs_sender
        lambda do |queue_url, body|
          require "aws-sdk-sqs"
          Aws::SQS::Client.new(region: "us-east-1", endpoint: @config.url("sqs"),
                               credentials: Aws::Credentials.new("fleet-dev", "fleet-dev"))
                          .send_message(queue_url: queue_url, message_body: body)
        end
      end
    end
  end
end
