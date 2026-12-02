# typed: strict
# frozen_string_literal: true

module Ui
  # Process-wide wiring for the UI controllers. The registry store and the Temporal
  # launcher are shared with the gateway (`Fleet::Gateway::Runtime`), so a signal sent from
  # a button reaches the same workflow the gateway would signal; only authentication is
  # UI-specific. Each collaborator can be replaced, which is how request specs inject
  # doubles. FLEET_UI_AUTH=oidc selects sign-in through the OIDC proxy; anything else
  # keeps the shared password.
  module Runtime
    class << self
      extend T::Sig

      sig { returns(Authenticator) }
      def authenticator
        @authenticator ||= T.let(authenticator_from_env(ENV.to_h), T.nilable(Authenticator))
      end

      sig { params(env: T::Hash[String, String]).returns(Authenticator) }
      def authenticator_from_env(env)
        if env["FLEET_UI_AUTH"].to_s.strip.casecmp?("oidc")
          ProxyAuthenticator.new(secret: env["FLEET_UI_PROXY_SECRET"], platform_group: env["FLEET_UI_PLATFORM_GROUP"])
        else
          PasswordAuthenticator.new(password: env["FLEET_UI_PASSWORD"])
        end
      end

      sig { params(authenticator: T.nilable(Authenticator)).void }
      attr_writer :authenticator

      sig { returns(Fleet::Registry::Store) }
      def store
        Fleet::Gateway::Runtime.store
      end

      sig { returns(::Registry::Queries) }
      def queries
        ::Registry::Queries.for(store)
      end

      sig { returns(RunSignals) }
      def signals
        RunSignals.new(store: store, launcher: Fleet::Gateway::Runtime.launcher)
      end

      sig { void }
      def reset!
        @authenticator = nil
      end
    end
  end
end
