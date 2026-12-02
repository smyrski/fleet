# typed: false
# frozen_string_literal: true

require_relative "boot"

require "rails"
require "active_model/railtie"
require "active_job/railtie"
require "active_record/railtie"
require "action_controller/railtie"
require "action_view/railtie"

Bundler.require(*Rails.groups)

module FleetPlatform
  # The Fleet control plane: registry (ActiveRecord), gateway and authority endpoints,
  # HTTP-mounted MCP servers, and later the UI. Domain code lives in lib/fleet and is
  # required explicitly (see config/initializers/fleet.rb); it is not Zeitwerk-autoloaded
  # because its constant names (Fleet::MCP) do not follow Rails inflection.
  class Application < Rails::Application
    config.load_defaults 8.1
    config.autoload_lib(ignore: %w[fleet tasks])
    config.active_job.queue_adapter = :inline
    config.generators.system_tests = nil
    config.time_zone = "UTC"
    # Temporal activity threads are long-lived and outnumber the pool: a query must borrow a
    # connection (`with_connection`), never lease one to the thread with `.connection`.
    config.active_record.permanent_connection_checkout = :disallowed
  end
end
