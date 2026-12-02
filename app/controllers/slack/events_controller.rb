# typed: strict
# frozen_string_literal: true

module Slack
  # POST /slack/events — the Events API: the one-time `url_verification` handshake and
  # `event_callback` envelopes (`app_mention`, `message`).
  class EventsController < BaseController
    extend T::Sig

    sig { void }
    def create
      payload = parse_object(verify!)
      case payload["type"]
      when "url_verification"
        render json: { challenge: payload["challenge"].to_s }
      when "event_callback"
        respond_with_outcome(runtime.events.handle(payload))
      else
        respond_with_outcome(Fleet::Gateway::Outcome.new(status: 200, body: {}))
      end
    end
  end
end
