# typed: strict
# frozen_string_literal: true

module Appa
  # POST /appa/authority — the Fleet approval authority the OpenAPPA runtime consults
  # (design §9.6). The bearer token is the run's own (Fleet::AppaIdentity.run_token,
  # signed with the `appa` source secret), which the sandbox's authority relay adds from
  # FLEET_APPA_AUTHORITY_TOKEN when it forwards the runtime's consult (the consult body
  # names no run; Fleet::Sandbox::Appa::Relay). It answers at once: 200 with the ruling of a
  # decided request, or 409 while a person has yet to decide (no answer upstream), with the
  # request id in X-Fleet-Approval-Request either way. The decision logic and the wire
  # format live in Fleet::Gateway::Authority.
  class AuthorityController < Gateway::BaseController
    extend T::Sig

    SOURCE = "appa"

    sig { void }
    def create
      body = raw_body
      run_id = runtime.auth.run_from_bearer(SOURCE, request.headers["Authorization"])
      raise Fleet::Gateway::HttpError.new(401, "unauthorized") if run_id.nil?
      unless runtime.rate_limiter.allow?(SOURCE)
        raise Fleet::Gateway::HttpError.new(429, "rate limit exceeded for #{SOURCE}")
      end

      consult = Fleet::Gateway::Authority.parse(parse_object(body), run_id)
      answer = runtime.authority.decide(consult)
      response.headers[Fleet::Gateway::Authority::REQUEST_HEADER] = answer.request_id
      render json: answer.to_wire, status: answer.status
    end
  end
end
