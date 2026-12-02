# typed: strict
# frozen_string_literal: true

module Gateway
  # Shared behaviour of the gateway endpoints (design §7.3): source authentication over the
  # raw body, per-source rate limiting, JSON errors as `{"error": "..."}` that never carry a
  # secret, and the request id Rails already stamps on every response.
  class BaseController < ActionController::API
    extend T::Sig

    MAX_BODY_BYTES = T.let(1024 * 1024, Integer)

    rescue_from StandardError, with: :render_internal_error
    rescue_from Fleet::Gateway::HttpError, with: :render_http_error
    rescue_from ActionDispatch::Http::Parameters::ParseError, JSON::ParserError, with: :render_bad_json

    private

    sig { returns(T.class_of(Fleet::Gateway::Runtime)) }
    def runtime
      Fleet::Gateway::Runtime
    end

    sig { returns(Fleet::Gateway::Ingress) }
    def ingress
      @ingress ||= T.let(runtime.ingress, T.nilable(Fleet::Gateway::Ingress))
    end

    # Reads the raw body, authenticates `source` with the allowed methods, applies the
    # per-source rate limit, and returns the body for parsing.
    sig { params(source: String, methods: T::Array[Symbol]).returns(String) }
    def authenticate!(source, methods:)
      body = raw_body
      ok = runtime.auth.authorized?(source, authorization: request.headers["Authorization"],
                                            signature: request.headers["X-Fleet-Signature"], body: body,
                                            methods: methods)
      admit!(source, ok)
      body
    end

    # Raises 401 unless `authorized`, then 429 when `source` is over its rate limit.
    sig { params(source: String, authorized: T::Boolean).void }
    def admit!(source, authorized)
      raise Fleet::Gateway::HttpError.new(401, "unauthorized") unless authorized
      return if runtime.rate_limiter.allow?(source)

      raise Fleet::Gateway::HttpError.new(429, "rate limit exceeded for #{source}")
    end

    sig { returns(String) }
    def raw_body
      body = request.raw_post.to_s
      raise Fleet::Gateway::HttpError.new(413, "body exceeds #{MAX_BODY_BYTES} bytes") if body.bytesize > MAX_BODY_BYTES

      body
    end

    sig { params(body: String).returns(T::Hash[String, T.untyped]) }
    def parse_object(body)
      parsed = body.strip.empty? ? {} : JSON.parse(body)
      raise Fleet::Gateway::HttpError.new(400, "body must be a JSON object") unless parsed.is_a?(Hash)

      parsed
    end

    sig { returns(Fleet::Contracts::AgentRef) }
    def agent_ref
      Fleet::Contracts::AgentRef.new(team: params[:team].to_s, name: params[:agent].to_s)
    end

    sig { params(outcome: Fleet::Gateway::Outcome).void }
    def respond_with_outcome(outcome)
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
      runtime.logger.error("gateway unhandled #{error.class}: #{error.message}")
      render json: { error: "internal error" }, status: :internal_server_error
    end
  end
end
