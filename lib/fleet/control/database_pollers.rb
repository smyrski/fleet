# typed: strict
# frozen_string_literal: true

require "temporalio/activity"
require "temporalio/client"
require "temporalio/workflow"
require "sorbet-runtime"
require "fleet/contracts"
require "fleet/registry"
require "fleet/control/database_poller"

module Fleet
  module Control
    # Keeps one Temporal Schedule per database trigger (design §7.4, §8.8a): created for a
    # trigger of an active agent version, updated when its interval changes, deleted when
    # the trigger or the agent goes away. Each schedule starts `DatabasePollWorkflow` on
    # `control` with overlap SKIP, so a trigger never has two ticks in flight. The sync runs
    # at control worker boot and every minute from its own schedule.
    module DatabasePollers
      extend T::Sig

      SYNC_SCHEDULE_ID = "fleet-dbpoll-sync"
      SYNC_INTERVAL_SECONDS = 60

      class SyncResult < T::Struct
        include Contracts::Serializable

        const :created, T::Array[String], default: []
        const :updated, T::Array[String], default: []
        const :deleted, T::Array[String], default: []
      end

      sig { params(client: Temporalio::Client, store: Registry::Store).returns(SyncResult) }
      def self.sync(client, store)
        desired = DatabasePoller.targets(store).to_h { |t| [t.key, t] }
        listed = listed_schedules(client)
        result = SyncResult.new
        desired.each do |key, target|
          if !listed.key?(key)
            (upsert(client, key, schedule(target)) == :created ? result.created : result.updated) << key
          elsif listed[key] != [target.trigger.interval_seconds]
            upsert(client, key, schedule(target))
            result.updated << key
          end
        end
        (listed.keys - desired.keys).each do |key|
          client.schedule_handle(key).delete
          result.deleted << key
        end
        result
      end

      # The poller schedules Temporal knows about, with their interval lengths.
      sig { params(client: Temporalio::Client).returns(T::Hash[String, T.nilable(T::Array[Integer])]) }
      def self.listed_schedules(client)
        client.list_schedules.select { |d| d.id.start_with?(DatabasePoller::KEY_PREFIX) }
              .to_h { |d| [d.id, listed_intervals(d)] }
      end

      # Creates the schedule, or replaces it when it already exists (the listing is
      # eventually consistent, so a schedule created moments ago may not be listed yet).
      sig { params(client: Temporalio::Client, id: String, schedule: Temporalio::Client::Schedule).returns(Symbol) }
      def self.upsert(client, id, schedule)
        client.create_schedule(id, schedule)
        :created
      rescue Temporalio::Error::ScheduleAlreadyRunningError
        client.schedule_handle(id).update { |_input| Temporalio::Client::Schedule::Update.new(schedule: schedule) }
        :updated
      end

      sig { params(target: DatabasePoller::Target).returns(Temporalio::Client::Schedule) }
      def self.schedule(target)
        input = { "team" => target.agent.team, "name" => target.agent.name, "index" => target.index }
        interval(DatabasePollWorkflow, input, id: "#{target.key}-tick", every: target.trigger.interval_seconds,
                                              timeout: DatabasePollWorkflow::TICK_TIMEOUT_SECONDS)
      end

      # The sync's own schedule, created once like the reaper's.
      sig { params(client: Temporalio::Client).returns(Temporalio::Client::ScheduleHandle) }
      def self.ensure_sync(client)
        client.create_schedule(SYNC_SCHEDULE_ID,
                               interval(DatabasePollerSyncWorkflow, {}, id: "#{SYNC_SCHEDULE_ID}-run",
                                                                        every: SYNC_INTERVAL_SECONDS,
                                                                        timeout: SYNC_INTERVAL_SECONDS))
      rescue Temporalio::Error::ScheduleAlreadyRunningError
        client.schedule_handle(SYNC_SCHEDULE_ID)
      end

      sig do
        params(workflow: T.class_of(Temporalio::Workflow::Definition), input: T::Hash[String, T.untyped], id: String,
               every: Integer, timeout: Integer).returns(Temporalio::Client::Schedule)
      end
      def self.interval(workflow, input, id:, every:, timeout:)
        Temporalio::Client::Schedule.new(
          action: Temporalio::Client::Schedule::Action::StartWorkflow.new(
            workflow, input, id: id, task_queue: DatabasePollWorkflow::TASK_QUEUE, execution_timeout: timeout
          ),
          spec: Temporalio::Client::Schedule::Spec.new(
            intervals: [Temporalio::Client::Schedule::Spec::Interval.new(every: every)]
          ),
          policy: Temporalio::Client::Schedule::Policy.new(overlap: Temporalio::Client::Schedule::OverlapPolicy::SKIP)
        )
      end

      # Interval lengths in whole seconds as the listing reports them; nil when the server
      # lists no schedule details (older servers without advanced visibility).
      sig { params(description: Temporalio::Client::Schedule::List::Description).returns(T.nilable(T::Array[Integer])) }
      def self.listed_intervals(description)
        schedule = description.schedule
        schedule.nil? ? nil : schedule.spec.intervals.map { |i| i.every.to_i }
      end
    end

    # `dbpoll.sync`: reconciles the poller schedules with the registry.
    class DatabasePollerSyncActivity < Temporalio::Activity::Definition
      extend T::Sig

      activity_name "dbpoll.sync"

      sig { params(client: Temporalio::Client, store: Registry::Store).void }
      def initialize(client:, store:)
        super()
        @client = client
        @store = store
      end

      sig { params(_raw: T.untyped).returns(T::Hash[String, T.untyped]) }
      def execute(_raw = nil)
        DatabasePollers.sync(@client, @store).to_h
      end
    end

    class DatabasePollerSyncWorkflow < Temporalio::Workflow::Definition
      extend T::Sig

      workflow_name "DatabasePollerSyncWorkflow"

      sig { params(_input: T.untyped).returns(T.untyped) }
      def execute(_input = nil)
        Temporalio::Workflow.execute_activity(
          "dbpoll.sync", {}, task_queue: DatabasePollWorkflow::TASK_QUEUE, start_to_close_timeout: 50,
                             retry_policy: Temporalio::RetryPolicy.new(max_attempts: 1)
        )
      end
    end
  end
end
