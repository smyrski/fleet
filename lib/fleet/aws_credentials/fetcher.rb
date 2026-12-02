# typed: strict
# frozen_string_literal: true

require "time"
require "sorbet-runtime"

module Fleet
  module AwsCredentials
    extend T::Sig

    # A credential source could not produce credentials: the message names the source (role
    # ARN, token file or endpoint) and what went wrong.
    class Error < StandardError; end

    Clock = T.type_alias { T.proc.returns(Integer) }

    # Every variable through which a process picks up an AWS identity of its own: the chain
    # below plus the SDKs' profile files. Control never passes these to a sandbox.
    IDENTITY_ENV = %w[
      AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
      AWS_ROLE_ARN AWS_WEB_IDENTITY_TOKEN_FILE AWS_ROLE_SESSION_NAME
      AWS_CONTAINER_CREDENTIALS_FULL_URI AWS_CONTAINER_CREDENTIALS_RELATIVE_URI
      AWS_CONTAINER_AUTHORIZATION_TOKEN AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE
      AWS_PROFILE AWS_DEFAULT_PROFILE AWS_SHARED_CREDENTIALS_FILE AWS_CONFIG_FILE
    ].freeze

    # Wall-clock epoch milliseconds. Credential expiry is a wall-clock instant, so refresh
    # decisions compare against this rather than the monotonic clock.
    WALL_MS = T.let(-> { Integer(Process.clock_gettime(Process::CLOCK_REALTIME, :millisecond)) }, Clock)

    # One set of credentials as a source issued them. `expires_at_ms` is epoch milliseconds;
    # nil means they do not expire (static keys).
    class Snapshot < T::Struct
      const :access_key_id, String
      const :secret_access_key, String
      const :session_token, T.nilable(String), default: nil
      const :expires_at_ms, T.nilable(Integer), default: nil
    end

    # Produces a fresh Snapshot on every call. Fetchers do no caching of their own: Source
    # decides when to call them. Every failure is raised as Error.
    module Fetcher
      extend T::Sig
      extend T::Helpers
      include Kernel

      interface!

      sig { abstract.returns(Snapshot) }
      def fetch; end

      # Where the credentials come from, for logs and error messages. Never a secret.
      sig { abstract.returns(String) }
      def description; end
    end

    # Static keys from the environment: AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY and an
    # optional AWS_SESSION_TOKEN. They never expire as far as Fleet can tell, so they are
    # fetched once.
    class Static
      extend T::Sig
      include Fetcher

      sig { params(snapshot: Snapshot).void }
      def initialize(snapshot)
        @snapshot = snapshot
      end

      sig { override.returns(Snapshot) }
      def fetch = @snapshot

      sig { override.returns(String) }
      def description = "static keys (AWS_ACCESS_KEY_ID)"
    end

    # The variable's value, or nil when it is unset or empty.
    sig { params(env: T::Hash[String, T.nilable(String)], name: String).returns(T.nilable(String)) }
    def self.present(env, name)
      value = env[name]
      value.nil? || value.empty? ? nil : value
    end

    # Epoch milliseconds of a Time, in integer arithmetic.
    sig { params(time: Time).returns(Integer) }
    def self.epoch_ms(time)
      (time.to_i * 1000) + Integer(time.usec / 1000)
    end
  end
end
