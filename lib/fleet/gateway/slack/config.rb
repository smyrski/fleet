# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/control/slack/client"

module Fleet
  module Gateway
    module Slack
      # Slack app settings from the environment. Both secrets are redacted by `inspect`;
      # the integration is off until both are set.
      class Config < T::Struct
        extend T::Sig

        const :signing_secret, T.nilable(String), default: nil
        const :bot_token, T.nilable(String), default: nil
        const :app_id, T.nilable(String), default: nil
        # The Web API root; tests and e2e point it at a stub.
        const :api_url, String, default: Control::Slack::Client::BASE_URL

        sig { params(env: T::Hash[String, T.nilable(String)]).returns(Config) }
        def self.from_env(env)
          new(signing_secret: present(env["SLACK_SIGNING_SECRET"]), bot_token: present(env["SLACK_BOT_TOKEN"]),
              app_id: present(env["SLACK_APP_ID"]),
              api_url: present(env["SLACK_API_URL"]) || Control::Slack::Client::BASE_URL)
        end

        sig { params(value: T.nilable(String)).returns(T.nilable(String)) }
        def self.present(value)
          value.nil? || value.strip.empty? ? nil : value.strip
        end

        sig { returns(T::Boolean) }
        def configured?
          !signing_secret.nil? && !bot_token.nil?
        end

        sig { returns(String) }
        def inspect
          "#<#{self.class.name} app_id=#{app_id.inspect} api_url=#{api_url} signing_secret=#{redact(signing_secret)} " \
            "bot_token=#{redact(bot_token)}>"
        end

        private

        sig { params(value: T.nilable(String)).returns(String) }
        def redact(value)
          value.nil? ? "nil" : "[REDACTED]"
        end
      end
    end
  end
end
