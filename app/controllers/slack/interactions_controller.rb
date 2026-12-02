# typed: strict
# frozen_string_literal: true

module Slack
  # POST /slack/interactions — Block Kit interactivity. Slack sends a form with one
  # `payload` field holding the JSON interaction (`block_actions` for the approval buttons).
  class InteractionsController < BaseController
    extend T::Sig

    sig { void }
    def create
      verify!
      raw = request.request_parameters["payload"]
      raise Fleet::Gateway::HttpError.new(400, "payload is required") unless raw.is_a?(String)

      respond_with_outcome(runtime.interactions.handle(parse_object(raw)))
    end
  end
end
