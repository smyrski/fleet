# typed: strict
# frozen_string_literal: true

require "logger"
require "sorbet-runtime"
require "fleet/contracts"
require "fleet/registry"
require "fleet/schema/queue_trigger"
require "fleet/control/gateway_client"
require "fleet/control/queue_source"

module Fleet
  module Control
    # Consumes one queue trigger (design §7.5): long-polls the queue, hands each message to
    # the gateway, and acknowledges it according to the gateway's answer. Delivery is at
    # least once; the gateway's event-id receipt makes a redelivered message start nothing.
    #
    #   accepted or deduplicated (202, 200)   delete
    #   invalid, recorded as rejected (422)   delete: redelivery cannot fix it
    #   quota_exceeded (503)                  keep: redelivered after the visibility timeout,
    #                                         dead-lettered by the queue's redrive policy
    #   too large to hand over (413)          keep: dead-lettered the same way
    #   backpressure (max_parallel 503, 429,  hold: wait with backoff, extend the visibility
    #   404) or a gateway/network error       of the rest of the batch, and retry the same
    #                                         message; receive nothing new meanwhile
    #
    # Holding instead of handing back keeps a backlog from burning its receive count (and
    # landing in the dead-letter queue) while the agent is merely busy. `stop` ends the loop
    # at the next message boundary and hands every message not yet decided back to the
    # queue at once; a receive in progress finishes its long poll first.
    class QueueConsumer
      extend T::Sig

      KEY_PREFIX = "fleet-queue:"
      # Long-poll wait per receive; also the longest a stop waits for an idle consumer.
      WAIT_SECONDS = 10
      INITIAL_BACKOFF_MS = 1_000
      MAX_BACKOFF_MS = 30_000

      DELETE = :delete
      KEEP = :keep
      RETRY = :retry

      # A queue trigger of an active agent version, by its position in `spec.triggers`.
      # `config` is the verbatim trigger, so a changed trigger restarts its consumer.
      class Target < T::Struct
        extend T::Sig

        const :agent, Contracts::AgentRef
        const :index, Integer
        const :trigger, Schema::QueueTrigger
        const :config, T::Hash[String, T.untyped]

        sig { returns(String) }
        def key
          "#{KEY_PREFIX}#{agent}:#{index}"
        end
      end

      # Every queue trigger across the active agent versions. A trigger that does not parse
      # is left out (the validator should have refused it).
      sig { params(store: Registry::Store).returns(T::Array[Target]) }
      def self.targets(store)
        store.active_agent_versions.flat_map do |version|
          agent = Contracts::AgentRef.new(team: version.team, name: version.name)
          version.triggers.each_with_index.filter_map do |config, index|
            trigger = parse(config)
            trigger && Target.new(agent: agent, index: index, trigger: trigger, config: config)
          end
        end
      end

      sig { params(config: T::Hash[String, T.untyped]).returns(T.nilable(Schema::QueueTrigger)) }
      def self.parse(config)
        return nil unless config["type"] == "queue"

        Schema::QueueTrigger.parse(config)
      rescue KeyError, ArgumentError, TypeError
        nil
      end

      sig { returns(Target) }
      attr_reader :target

      sig do
        params(target: Target, source: QueueSource, gateway: GatewayClient, logger: Logger,
               initial_backoff_ms: Integer).void
      end
      def initialize(target:, source:, gateway:, logger:, initial_backoff_ms: INITIAL_BACKOFF_MS)
        @target = target
        @source = source
        @gateway = gateway
        @logger = logger
        @stop = T.let(Thread::Queue.new, Thread::Queue)
        @initial_backoff_ms = initial_backoff_ms
        @backoff_ms = initial_backoff_ms
      end

      # Receives and handles batches until `stop`.
      sig { void }
      def run
        process(receive) until stopped?
      end

      sig { void }
      def stop
        @stop.close
      end

      sig { returns(T::Boolean) }
      def stopped?
        @stop.closed?
      end

      private

      sig { returns(T::Array[ReceivedMessage]) }
      def receive
        @source.receive(max: trigger.batch_size, wait_seconds: WAIT_SECONDS,
                        visibility_seconds: trigger.visibility_timeout_seconds)
      rescue StandardError => e
        @logger.error("queue #{target.key}: receive failed: #{e.class}: #{e.message}")
        pause
        []
      end

      sig { params(messages: T::Array[ReceivedMessage]).void }
      def process(messages)
        pending = messages
        until pending.empty?
          return release(pending) if stopped?

          case decide(pending.fetch(0))
          when DELETE then acknowledge(pending.fetch(0))
          when RETRY
            pause
            pending = hold(pending)
            next
          end
          pending = pending.drop(1)
        end
      end

      # What to do with one message, from the gateway's answer.
      sig { params(message: ReceivedMessage).returns(Symbol) }
      def decide(message)
        delivery = @gateway.deliver(target.agent, event(message))
        status = delivery.status
        if delivery.accepted? || status == 422
          @logger.warn("queue #{target.key}: dropped invalid message #{message.id}: #{delivery.body['error']}") if
            status == 422
          @backoff_ms = @initial_backoff_ms
          return DELETE
        end
        return KEEP if keep?(message, delivery)

        @logger.info("queue #{target.key}: gateway pushed back (HTTP #{status}) on #{message.id}; holding it")
        RETRY
      rescue StandardError => e
        @logger.error("queue #{target.key}: delivering #{message.id} failed: #{e.class}: #{e.message}")
        RETRY
      end

      sig { params(message: ReceivedMessage, delivery: GatewayClient::Delivery).returns(T::Boolean) }
      def keep?(message, delivery)
        if delivery.quota_exceeded?
          @logger.warn("queue #{target.key}: #{message.id} refused (#{delivery.body['reason']}); left for " \
                       "redelivery and the queue's dead-letter policy")
        elsif delivery.status == 413
          @logger.error("queue #{target.key}: #{message.id} is too large for the gateway; left for the queue's " \
                        "dead-letter policy")
        else
          return false
        end
        true
      end

      sig { params(message: ReceivedMessage).returns(T::Hash[String, T.untyped]) }
      def event(message)
        { "consumer" => target.key, "trigger_index" => target.index, "message_id" => message.id,
          "body" => message.body, "attributes" => message.attributes,
          "message_attributes" => message.message_attributes }
      end

      sig { params(message: ReceivedMessage).void }
      def acknowledge(message)
        @source.delete(message)
      rescue StandardError => e
        # Redelivered later; the gateway's receipt answers it as a duplicate.
        @logger.error("queue #{target.key}: deleting #{message.id} failed: #{e.class}: #{e.message}")
      end

      # Keeps the undecided messages hidden for another visibility timeout while the
      # consumer waits; on failure they stay as they are and expire on their own.
      sig { params(pending: T::Array[ReceivedMessage]).returns(T::Array[ReceivedMessage]) }
      def hold(pending)
        return pending if stopped?

        @source.change_visibility(pending, trigger.visibility_timeout_seconds)
      rescue StandardError => e
        @logger.error("queue #{target.key}: extending visibility failed: #{e.class}: #{e.message}")
        pending
      end

      sig { params(pending: T::Array[ReceivedMessage]).void }
      def release(pending)
        @source.change_visibility(pending, 0)
      rescue StandardError => e
        @logger.error("queue #{target.key}: handing back #{pending.size} messages failed: #{e.class}: #{e.message}")
      end

      # Waits out the current backoff (cut short by `stop`) and doubles it, up to half the
      # visibility timeout so a held message is extended before it reappears.
      sig { void }
      def pause
        @stop.pop(timeout: Rational(@backoff_ms, 1000))
        cap = [MAX_BACKOFF_MS, trigger.visibility_timeout_seconds * 500].min
        @backoff_ms = [@backoff_ms * 2, cap].min
      end

      sig { returns(Schema::QueueTrigger) }
      def trigger
        target.trigger
      end
    end
  end
end
