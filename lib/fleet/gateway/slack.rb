# typed: strict
# frozen_string_literal: true

require "fleet/gateway/slack/signature"
require "fleet/gateway/slack/config"
require "fleet/gateway/slack/approvers"
require "fleet/gateway/slack/router"
require "fleet/gateway/slack/receipts"
require "fleet/gateway/slack/access"
require "fleet/gateway/slack/app"
require "fleet/gateway/slack/events"
require "fleet/gateway/slack/interactions"
require "fleet/gateway/slack/commands"
require "fleet/gateway/slack/runtime"

module Fleet
  module Gateway
    # The Slack app (design §14): request signing, mention routing, thread replies as
    # `human_message` signals, Block Kit approvals, and the `/fleet` slash command. The HTTP
    # surface is app/controllers/slack; the Web API client and Block Kit layouts are shared
    # with the control worker's sink under Fleet::Control::Slack.
    module Slack
    end
  end
end
