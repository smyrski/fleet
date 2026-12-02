# typed: false
# frozen_string_literal: true

# Rails-only: Fleet::Gateway depends on ActiveSupport, so lib/fleet.rb does not require it.
require "fleet/gateway"

# Gateway wiring (design §7): configuration comes from the environment and the platform
# values file via Fleet::Gateway::Config, read here so a malformed setting (a team cap in
# FLEET_PLATFORM_VALUES, say) stops the process at boot with its path; the Temporal client
# connects lazily on the first trigger.
Fleet::Gateway::Runtime.logger = Rails.logger
Fleet::Gateway::Runtime.config
