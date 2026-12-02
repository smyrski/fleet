# This file is used by Rack-based servers to start the application.

require_relative "config/environment"

# Tracing (design §17) is set up here rather than in an initializer: the workers boot the
# same Rails environment (FLEET_BOOT_FILE) and set up tracing under their own names.
require "fleet/telemetry"
Fleet::Telemetry.setup(service_name: "fleet-gateway")

run Fleet::Telemetry.rack(Rails.application, skip: ["/healthz"])
Rails.application.load_server
