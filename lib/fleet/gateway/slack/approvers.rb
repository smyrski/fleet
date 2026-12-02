# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/control/slack/client"

module Fleet
  module Gateway
    module Slack
      # Resolves `approvers` entries (design §14) against a Slack user: a bare entry is a
      # Slack user id, an `@handle` is a user group whose members come from
      # `usergroups.list` (cached briefly per process; membership is read-only data, so a
      # replica-local cache is safe under §8.8a).
      class Approvers
        extend T::Sig

        Clock = T.type_alias { T.proc.returns(Integer) }
        # Monotonic milliseconds.
        MONOTONIC = T.let(-> { T.cast(Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond), Integer) }, Clock)

        sig { params(client: Control::Slack::Client, ttl_ms: Integer, clock: Clock).void }
        def initialize(client:, ttl_ms: 60_000, clock: MONOTONIC)
          @client = client
          @ttl = ttl_ms
          @clock = clock
          @mutex = T.let(Mutex.new, Mutex)
          @groups = T.let(nil, T.nilable(T::Hash[String, T::Array[String]])) # handle => user ids
          @fetched_at = T.let(nil, T.nilable(Integer))
        end

        # True when `user_id` is one of `entries` directly or through a group handle.
        sig { params(user_id: String, entries: T::Array[String]).returns(T::Boolean) }
        def member?(user_id, entries)
          return false if entries.empty?

          direct, handles = entries.partition { |entry| !entry.start_with?("@") }
          return true if direct.include?(user_id)
          return false if handles.empty?

          members = groups
          handles.any? { |handle| members.fetch(handle.delete_prefix("@"), []).include?(user_id) }
        end

        private

        sig { returns(T::Hash[String, T::Array[String]]) }
        def groups
          @mutex.synchronize do
            now = @clock.call
            fetched = @fetched_at
            cached = @groups
            if cached && fetched && now - fetched <= @ttl
              cached
            else
              @fetched_at = now
              @groups = @client.usergroups.to_h { |group| [group.fetch("handle").to_s, group.fetch("users")] }
            end
          end
        end
      end
    end
  end
end
