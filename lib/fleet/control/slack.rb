# typed: strict
# frozen_string_literal: true

require "fleet/control/slack/client"
require "fleet/control/slack/blocks"
require "fleet/control/slack/threads"

module Fleet
  module Control
    # Slack pieces shared by the control worker's sink and the gateway's Slack app: the Web
    # API client, Block Kit layouts, and the registry-backed run <-> thread mapping.
    module Slack
    end
  end
end
