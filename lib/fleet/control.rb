# typed: strict
# frozen_string_literal: true

require "fleet/control/config"
require "fleet/control/components"
require "fleet/control/vault"
require "fleet/control/sandbox_index"
require "fleet/control/slack"
require "fleet/control/notifier"
require "fleet/control/sandbox/backend"
require "fleet/control/sandbox/environment"
require "fleet/control/sandbox/local_backend"
require "fleet/control/sandbox/kubectl"
require "fleet/control/sandbox/manifests"
require "fleet/control/sandbox/kubernetes_backend"
require "fleet/control/sandbox/activities"
require "fleet/control/activities"
require "fleet/control/reaper"
require "fleet/control/schedules"
require "fleet/control/database_driver"
require "fleet/control/gateway_client"
require "fleet/control/database_poller"
require "fleet/control/database_pollers"
require "fleet/control/queue_source"
require "fleet/control/queue_consumer"
require "fleet/control/queue_consumers"
require "fleet/control/worker"
require "fleet/control/local_runner"

module Fleet
  # Sandbox lifecycle, Vault, registry writes, notifications, the reaper, and the database
  # pollers: everything that polls the `control` task queue (design §7.4, §8.5, §18).
  module Control
  end
end
