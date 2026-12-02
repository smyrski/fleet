# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/registry"
require "fleet/control/config"
require "fleet/control/vault"
require "fleet/control/notifier"
require "fleet/control/sandbox/backend"

module Fleet
  module Control
    # Every collaborator the control activities share, built once at boot (see
    # `Worker.components`) and handed to each activity instance.
    class Components < T::Struct
      const :config, Config
      const :store, Registry::Store
      const :vault, T.nilable(Vault), default: nil
      const :backends, T::Hash[String, Sandbox::Backend], default: {}
      const :notifier, Notifier, default: Notifier.new
    end
  end
end
