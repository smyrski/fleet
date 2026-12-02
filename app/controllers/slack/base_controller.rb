# typed: strict
# frozen_string_literal: true

module Slack
  # Shared behaviour of the Slack endpoints (design §14): request signing over the raw body
  # with the replay window, the per-source rate limit, and JSON errors that carry no
  # secret. Handlers answer within Slack's 3-second budget because the Temporal work they
  # do is a start or a signal; nothing waits on a run.
  class BaseController < ActionController::API
    extend T::Sig

    MAX_BODY_BYTES = T.let(1024 * 1024, Integer)
    SOURCE = "slack"

    rescue_from StandardError, with: :render_internal_error
    rescue_from Fleet::Gateway::HttpError, with: :render_http_error
    rescue_from ActionDispatch::Http::Parameters::ParseError, JSON::ParserError, with: :render_bad_json

    private

    sig { returns(T.class_of(Fleet::Gateway::Slack::Runtime)) }
    def runtime
      Fleet::Gateway::Slack::Runtime
    end

    # Verifies the Slack signature and applies the rate limit; returns the raw body.
    sig { returns(String) }
    def verify!
      config = runtime.config
      raise Fleet::Gateway::HttpError.new(503, "Slack is not configured") unless config.configured?

      body = request.raw_post.to_s
      raise Fleet::Gateway::HttpError.new(413, "body exceeds #{MAX_BODY_BYTES} bytes") if body.bytesize > MAX_BODY_BYTES

      ok = Fleet::Gateway::Slack::Signature.valid?(secret: config.signing_secret,
                                                   timestamp: request.headers["X-Slack-Request-Timestamp"],
                                                   signature: request.headers["X-Slack-Signature"], body: body,
                                                   now: Time.now.to_i)
      raise Fleet::Gateway::HttpError.new(401, "invalid Slack signature") unless ok
      unless Fleet::Gateway::Runtime.rate_limiter.allow?(SOURCE)
        raise Fleet::Gateway::HttpError.new(429, "rate limit exceeded for #{SOURCE}")
      end

      body
    end

    sig { params(body: String).returns(T::Hash[String, T.untyped]) }
    def parse_object(body)
      parsed = body.strip.empty? ? {} : JSON.parse(body)
      raise Fleet::Gateway::HttpError.new(400, "body must be a JSON object") unless parsed.is_a?(Hash)

      parsed
    end

    # Slack retries deliveries it considers failed; the header tells it not to.
    sig { params(outcome: Fleet::Gateway::Outcome).void }
    def respond_with_outcome(outcome)
      response.set_header("X-Slack-No-Retry", "1")
      render json: outcome.body, status: outcome.status
    end

    sig { params(error: Fleet::Gateway::HttpError).void }
    def render_http_error(error)
      render json: { error: error.message }, status: error.status
    end

    sig { params(_error: StandardError).void }
    def render_bad_json(_error)
      render json: { error: "invalid JSON body" }, status: :bad_request
    end

    sig { params(error: StandardError).void }
    def render_internal_error(error)
      Fleet::Gateway::Runtime.logger.error("slack unhandled #{error.class}: #{error.message}")
      render json: { error: "internal error" }, status: :internal_server_error
    end
  end
end
