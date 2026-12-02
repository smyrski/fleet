# typed: strict
# frozen_string_literal: true

module Slack
  # POST /slack/commands — the `/fleet` slash command, delivered as a form. The JSON answer
  # is the ephemeral response Slack shows the caller.
  class CommandsController < BaseController
    extend T::Sig

    sig { void }
    def create
      verify!
      fields = request.request_parameters.to_h.select { |key, value| key.is_a?(String) && value.is_a?(String) }
      respond_with_outcome(runtime.commands.handle(fields))
    end
  end
end
