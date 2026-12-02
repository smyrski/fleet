# typed: strict
# frozen_string_literal: true

require "logger"
require "aws-sigv4"
require "sorbet-runtime"
require "fleet/aws_credentials/fetcher"

module Fleet
  module AwsCredentials
    # Hands out current credentials from one Fetcher, refreshing them ahead of expiry. It
    # responds to `#credentials`, so it is an `Aws::Sigv4::Signer` credentials provider.
    #
    # Refresh point: `expires - min(refresh_ahead_ms, lifetime / 2)`, where lifetime is
    # measured from the fetch. With STS's usual hour-long sessions that is five minutes
    # before expiry; very short sessions refresh at half-life, so a request is never signed
    # with credentials about to lapse. All clocks are integer epoch milliseconds.
    #
    # Thread-safe: the current entry is one immutable object swapped under a mutex, so
    # concurrent activities read it without locking, and when it is due exactly one of them
    # fetches while the rest wait for its result instead of fetching again.
    #
    # A failed refresh raises Error unless the current credentials have not expired yet; then
    # it logs, keeps serving them, and retries no sooner than `retry_after_failure_ms` later,
    # so an STS outage near the refresh point does not fail every request or flood STS.
    class Source
      extend T::Sig

      DEFAULT_REFRESH_AHEAD_MS = 300_000
      RETRY_AFTER_FAILURE_MS = 5_000

      # The credentials in use and when to replace them (nil for static keys).
      class Entry < T::Struct
        const :credentials, Aws::Sigv4::Credentials
        const :expires_at_ms, T.nilable(Integer)
        const :refresh_at_ms, T.nilable(Integer)
      end

      sig do
        params(fetcher: Fetcher, refresh_ahead_ms: Integer, retry_after_failure_ms: Integer, clock: Clock,
               logger: Logger).void
      end
      def initialize(fetcher:, refresh_ahead_ms: DEFAULT_REFRESH_AHEAD_MS,
                     retry_after_failure_ms: RETRY_AFTER_FAILURE_MS, clock: WALL_MS, logger: Logger.new(IO::NULL))
        @fetcher = fetcher
        @refresh_ahead_ms = refresh_ahead_ms
        @retry_after_failure_ms = retry_after_failure_ms
        @clock = clock
        @logger = logger
        @mutex = T.let(Mutex.new, Thread::Mutex)
        @entry = T.let(nil, T.nilable(Entry))
        @retry_at_ms = T.let(0, Integer)
      end

      sig { returns(String) }
      def description = @fetcher.description

      # Credentials to sign one request with. Fetches on first use and when due.
      sig { returns(Aws::Sigv4::Credentials) }
      def credentials
        entry = @entry
        entry = refresh if entry.nil? || due?(entry, @clock.call)
        entry.credentials
      end

      # When the credentials in use expire (epoch ms), nil before the first fetch or for
      # static keys.
      sig { returns(T.nilable(Integer)) }
      def expires_at_ms = @entry&.expires_at_ms

      private

      sig { returns(Entry) }
      def refresh
        @mutex.synchronize do
          now = @clock.call
          entry = @entry
          # Another thread refreshed while this one waited, or a refresh just failed and the
          # current credentials are still good until the retry time.
          if entry && (!due?(entry, now) || (now < @retry_at_ms && live?(entry, now)))
            entry
          else
            fetch_entry(entry, now)
          end
        end
      end

      sig { params(current: T.nilable(Entry), now: Integer).returns(Entry) }
      def fetch_entry(current, now)
        @entry = build_entry(@fetcher.fetch, now)
      rescue Error => e
        raise if current.nil? || !live?(current, now)

        @retry_at_ms = now + @retry_after_failure_ms
        @logger.warn("#{e.message}; still signing with the current credentials, which expire at " \
                     "#{current.expires_at_ms} (epoch ms)")
        current
      end

      sig { params(snapshot: Snapshot, now: Integer).returns(Entry) }
      def build_entry(snapshot, now)
        expires = snapshot.expires_at_ms
        raise Error, "#{description}: the issued credentials expired at #{expires} (epoch ms), before now (#{now})" if
          expires && expires <= now

        credentials = Aws::Sigv4::Credentials.new(access_key_id: snapshot.access_key_id,
                                                  secret_access_key: snapshot.secret_access_key,
                                                  session_token: snapshot.session_token)
        refresh_at = expires && (expires - [@refresh_ahead_ms, (expires - now) / 2].min)
        Entry.new(credentials: credentials, expires_at_ms: expires, refresh_at_ms: refresh_at)
      end

      sig { params(entry: Entry, now: Integer).returns(T::Boolean) }
      def due?(entry, now)
        refresh_at = entry.refresh_at_ms
        !refresh_at.nil? && now >= refresh_at
      end

      # Only asked of an entry that is due, which always has an expiry.
      sig { params(entry: Entry, now: Integer).returns(T::Boolean) }
      def live?(entry, now)
        now < T.must(entry.expires_at_ms)
      end
    end
  end
end
