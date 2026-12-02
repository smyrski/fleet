# typed: strict
# frozen_string_literal: true

require "json"
require "net/http"
require "openssl"
require "uri"
require "sorbet-runtime"
require "fleet/contracts"

module Fleet
  module Control
    # Hands database-poller events and queue messages to the gateway (design §7.4, §7.5:
    # "events flow through the gateway's normal routing, dedupe, and concurrency rules"). Each
    # event is one POST to `<path_prefix>/<team>/<agent>` (`/webhooks/database` or
    # `/webhooks/queue`), HMAC-signed with that source's secret in the same
    # `X-Fleet-Signature: sha256=<hex>` form the gateway verifies for webhooks.
    class GatewayClient
      extend T::Sig

      PATH_PREFIX = "/webhooks/database"
      QUEUE_PATH_PREFIX = "/webhooks/queue"
      TIMEOUT_SECONDS = 15

      class Error < StandardError; end

      # What the gateway decided: `accepted` covers a started run and a deduplicated one;
      # `backpressure` is max_parallel or a quota (503), the source rate limit (429), or an
      # agent with no active version (404), all of which the poller retries on its next tick.
      # A queue consumer also tells a quota refusal apart, and gets two final answers: the
      # gateway recorded the message as invalid (422), or it is too large to hand over (413).
      class Delivery < T::Struct
        const :status, Integer
        const :body, T::Hash[String, T.untyped], default: {}

        extend T::Sig

        sig { returns(T::Boolean) }
        def accepted?
          [200, 202].include?(status)
        end

        sig { returns(T::Boolean) }
        def quota_exceeded?
          status == 503 && body["error"] == "quota_exceeded"
        end
      end

      BACKPRESSURE = [404, 429, 503].freeze
      FINAL = [413, 422].freeze

      sig { params(url: String, secret: String, path_prefix: String).void }
      def initialize(url:, secret:, path_prefix: PATH_PREFIX)
        @url = url
        @secret = secret
        @path_prefix = path_prefix
      end

      sig { params(body: String, secret: String).returns(String) }
      def self.sign(body, secret)
        "sha256=#{OpenSSL::HMAC.hexdigest('SHA256', secret, body)}"
      end

      # Posts one event. Raises on anything that is neither a decision nor backpressure
      # (5xx, 400, 401, network errors), so the tick fails and its cursor stays put, and a
      # queue consumer keeps the message.
      sig { params(agent: Contracts::AgentRef, event: T::Hash[String, T.untyped]).returns(Delivery) }
      def deliver(agent, event)
        uri = URI.join(@url, "#{@path_prefix}/#{agent.team}/#{agent.name}")
        body = JSON.generate(event)
        request = Net::HTTP::Post.new(uri)
        request["Content-Type"] = "application/json"
        request["X-Fleet-Signature"] = self.class.sign(body, @secret)
        request.body = body
        response = Net::HTTP.start(T.must(uri.host), uri.port, use_ssl: uri.scheme == "https",
                                                               open_timeout: TIMEOUT_SECONDS,
                                                               read_timeout: TIMEOUT_SECONDS) { |h| h.request(request) }
        status = response.code.to_i
        raise Error, "gateway returned HTTP #{status} for #{agent}" unless status < 300 || answered?(status)

        Delivery.new(status: status, body: parse(response.body))
      end

      private

      sig { params(status: Integer).returns(T::Boolean) }
      def answered?(status)
        BACKPRESSURE.include?(status) || FINAL.include?(status)
      end

      sig { params(raw: T.nilable(String)).returns(T::Hash[String, T.untyped]) }
      def parse(raw)
        parsed = JSON.parse(raw.to_s)
        parsed.is_a?(Hash) ? parsed : {}
      rescue JSON::ParserError
        {}
      end
    end
  end
end
