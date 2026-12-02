# typed: false
# frozen_string_literal: true

require "fleet/control/notifier"

# A notifier sink that keeps what it was given; `failure` (an exception) makes delivery
# raise it instead, the way a Slack outage would.
class RecordingSink < Fleet::Control::Notifier::Sink
  attr_reader :messages, :name
  attr_accessor :failure

  def initialize(name: "slack")
    super()
    @name = name
    @messages = []
    @failure = nil
  end

  def deliver(message)
    raise failure if failure

    @messages << message
  end
end
