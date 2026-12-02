# typed: strict
# frozen_string_literal: true

require "logger"
require "sorbet-runtime"
require "fleet/registry"
require "fleet/control/queue_consumer"

module Fleet
  module Control
    # Runs one QueueConsumer thread per queue trigger of an active agent version, inside
    # the control worker process (design §7.5). A sync at start and every minute after
    # starts consumers for new triggers, restarts those whose trigger changed or whose
    # thread died, and stops those whose trigger or agent went away. Every control replica
    # runs every consumer: SQS hands each message to one of them.
    class QueueConsumers
      extend T::Sig

      SYNC_INTERVAL_MS = 60_000
      # A stopping consumer finishes its long poll and the delivery in flight (the gateway
      # client's timeout) before it hands its messages back.
      STOP_TIMEOUT_MS = T.let((QueueConsumer::WAIT_SECONDS + GatewayClient::TIMEOUT_SECONDS + 5) * 1000, Integer)

      Factory = T.type_alias { T.proc.params(target: QueueConsumer::Target).returns(QueueConsumer) }

      class Running < T::Struct
        const :consumer, QueueConsumer
        const :thread, Thread
      end

      sig do
        params(store: Registry::Store, factory: Factory, logger: Logger, sync_interval_ms: Integer,
               stop_timeout_ms: Integer).void
      end
      def initialize(store:, factory:, logger:, sync_interval_ms: SYNC_INTERVAL_MS, stop_timeout_ms: STOP_TIMEOUT_MS)
        @store = store
        @factory = factory
        @logger = logger
        @sync_interval_ms = sync_interval_ms
        @stop_timeout_ms = stop_timeout_ms
        @running = T.let({}, T::Hash[String, Running])
        @stop = T.let(Thread::Queue.new, Thread::Queue)
        @thread = T.let(nil, T.nilable(Thread))
      end

      # Starts the sync loop in the background.
      sig { void }
      def start
        @thread = Thread.new do
          loop do
            sync
            @stop.pop(timeout: Rational(@sync_interval_ms, 1000))
            break if @stop.closed?
          end
        end
      end

      # The consumer keys running now.
      sig { returns(T::Array[String]) }
      def keys
        @running.keys
      end

      # Reconciles the running consumers with the registry. Never raises: a registry or
      # consumer-construction failure is logged and retried on the next sync.
      sig { void }
      def sync
        desired = QueueConsumer.targets(@store).to_h { |t| [t.key, t] }
        (@running.keys - desired.keys).each { |key| retire(key) }
        desired.each do |key, target|
          next if current?(@running[key], target)

          retire(key) if @running.key?(key)
          launch(target)
        end
      rescue StandardError => e
        @logger.error("queue consumers: sync failed: #{e.class}: #{e.message}")
      end

      # Stops the sync loop and every consumer, waiting up to the stop timeout for each to
      # hand back its messages; a consumer still busy after that is killed (its messages
      # reappear when their visibility timeout ends).
      sig { void }
      def stop
        @stop.close
        @thread&.join
        @running.each_value { |r| r.consumer.stop } # all at once; retire then waits for each
        @running.dup.each_key { |key| retire(key) }
      end

      private

      # A live consumer for the same trigger configuration.
      sig { params(running: T.nilable(Running), target: QueueConsumer::Target).returns(T::Boolean) }
      def current?(running, target)
        return false if running.nil?

        running.thread.alive? && running.consumer.target.config == target.config
      end

      sig { params(target: QueueConsumer::Target).void }
      def launch(target)
        consumer = @factory.call(target)
        thread = Thread.new do
          consumer.run
        rescue StandardError => e
          @logger.error("queue #{target.key}: consumer stopped: #{e.class}: #{e.message}")
        end
        @running[target.key] = Running.new(consumer: consumer, thread: thread)
        @logger.info("queue #{target.key}: consuming #{target.trigger.queue}")
      rescue StandardError => e
        @logger.error("queue #{target.key}: cannot start: #{e.class}: #{e.message}")
      end

      sig { params(key: String).void }
      def retire(key)
        running = T.must(@running.delete(key))
        running.consumer.stop
        thread = running.thread
        thread.kill unless thread.join(Rational(@stop_timeout_ms, 1000))
        @logger.info("queue #{key}: stopped")
      end
    end
  end
end
