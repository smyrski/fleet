# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/control/slack/client"
require "fleet/gateway/http_error"
require "fleet/gateway/runtime"
require "fleet/gateway/slack/access"
require "fleet/gateway/slack/app"
require "fleet/gateway/slack/approvers"
require "fleet/gateway/slack/commands"
require "fleet/gateway/slack/config"
require "fleet/gateway/slack/events"
require "fleet/gateway/slack/interactions"
require "fleet/gateway/slack/router"

module Fleet
  module Gateway
    module Slack
      # Process-wide wiring for the Slack controllers, layered on `Gateway::Runtime` for the
      # store, ingress, launcher, and logger. The Web API client and the user-group cache
      # are memoized; handlers are built per request like the ingress.
      module Runtime
        class << self
          extend T::Sig

          sig { returns(Config) }
          def config
            @config ||= T.let(Config.from_env(ENV.to_h), T.nilable(Config))
          end

          sig { params(config: T.nilable(Config)).void }
          attr_writer :config

          sig { returns(Control::Slack::Client) }
          def client
            @client ||= T.let(connect_client, T.nilable(Control::Slack::Client))
          end

          sig { params(client: T.nilable(Control::Slack::Client)).void }
          attr_writer :client

          sig { returns(Approvers) }
          def approvers
            @approvers ||= T.let(Approvers.new(client: client), T.nilable(Approvers))
          end

          sig { params(approvers: T.nilable(Approvers)).void }
          attr_writer :approvers

          sig { returns(Router) }
          def router
            @router ||= T.let(Router.new(store: Gateway::Runtime.store, client: client), T.nilable(Router))
          end

          sig { params(router: T.nilable(Router)).void }
          attr_writer :router

          sig { returns(App) }
          def app
            gateway = Gateway::Runtime
            App.new(store: gateway.store, ingress: gateway.ingress, launcher: gateway.launcher, client: client,
                    access: Access.new(store: gateway.store, approvers: approvers), router: router,
                    authority: gateway.authority, logger: gateway.logger)
          end

          sig { returns(Events) }
          def events
            Events.new(app: app)
          end

          sig { returns(Interactions) }
          def interactions
            Interactions.new(app: app)
          end

          sig { returns(Commands) }
          def commands
            Commands.new(app: app)
          end

          sig { void }
          def reset!
            @config = @client = @approvers = @router = nil
          end

          private

          sig { returns(Control::Slack::Client) }
          def connect_client
            token = config.bot_token
            raise HttpError.new(503, "Slack is not configured") if token.nil?

            Control::Slack::Client.new(token: token, base_url: config.api_url)
          end
        end
      end
    end
  end
end
