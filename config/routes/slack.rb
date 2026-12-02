# typed: false
# frozen_string_literal: true

# Slack app (design §14): Events API, Block Kit interactivity, the /fleet slash command.
post "/slack/events", to: "slack/events#create"
post "/slack/interactions", to: "slack/interactions#create"
post "/slack/commands", to: "slack/commands#create"
