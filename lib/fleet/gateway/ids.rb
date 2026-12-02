# typed: strict
# frozen_string_literal: true

require "active_support"
require "active_support/broadcast_logger"
require "logger"
require "securerandom"
require "time"

module Fleet
  module Gateway
    # A logger the gateway can write to: a plain Logger or Rails' broadcast logger.
    Log = T.type_alias { T.any(::Logger, ActiveSupport::BroadcastLogger) }

    # Identifier and timestamp helpers. Prefixes follow design §7.2 and §8.
    module Ids
      extend T::Sig

      Clock = T.type_alias { T.proc.returns(String) }
      # Injectable wall clock: ISO8601 UTC, the timestamp format of every record.
      CLOCK = T.let(-> { Time.now.utc.iso8601 }, Clock)

      sig { returns(String) }
      def self.event_id
        "evt_#{SecureRandom.uuid}"
      end

      sig { returns(String) }
      def self.run_id
        "run_#{SecureRandom.hex(12)}"
      end

      sig { returns(String) }
      def self.request_id
        SecureRandom.uuid
      end

      sig { returns(String) }
      def self.now
        CLOCK.call
      end
    end
  end
end
