# typed: strict
# frozen_string_literal: true

require "json"
require "stringio"
require "temporalio/client"
require "temporalio/worker"
require "sorbet-runtime"
require "fleet/contracts"
require "fleet/registry"
require "fleet/control/config"
require "fleet/control/worker"

module Fleet
  module Control
    # Drives one run end to end against a local Temporal dev server (design §15). Workers
    # for the `brain` and `control` queues run in this process; the sandbox worker is a
    # child process started by `LocalBackend`. The runner only knows how to build the
    # control worker; other components plug in through `worker_factories`, keyed by task
    # queue, each a `->(client, store) { Temporalio::Worker }`.
    class LocalRunner
      extend T::Sig

      WORKFLOW = "AgentRunWorkflow"
      BRAIN_QUEUE = "brain"
      STATUS_QUERY = "status"

      WorkerFactory = T.type_alias { T.proc.params(client: Temporalio::Client, store: Registry::Store).returns(Temporalio::Worker) }

      # Seconds between status queries while the run is in flight.
      sig { returns(Numeric) }
      attr_accessor :poll_interval

      sig do
        params(client: Temporalio::Client, store: Registry::Store, config: Config,
               worker_factories: T::Hash[Symbol, WorkerFactory], out: T.any(IO, StringIO)).void
      end
      def initialize(client:, store:, config:, worker_factories: {}, out: $stdout)
        @client = client
        @store = store
        @config = config
        @out = out
        @poll_interval = T.let(3, Numeric)
        @worker_factories = T.let({ control: control_factory }.merge(worker_factories), T::Hash[Symbol, WorkerFactory])
      end

      sig { params(run_input: Contracts::RunInput).returns(Contracts::RunOutcome) }
      def run(run_input)
        workers = @worker_factories.values.map { |factory| factory.call(@client, @store) }
        T.unsafe(Temporalio::Worker).run_all(*workers) { execute(run_input) }
      ensure
        stop_sandbox(run_input.run_id)
      end

      sig { params(run_input: Contracts::RunInput).returns(String) }
      def workflow_id(run_input)
        "agent:#{run_input.plan.agent}:#{run_input.trigger.dedupe_key}"
      end

      private

      # The workers live in this process, so when it leaves (a finished run, an error, a
      # Ctrl-C) nothing else will stop the run's sandbox, which sits in its own process
      # group. The workflow's own stop normally got there first and this is a no-op.
      sig { params(run_id: String).void }
      def stop_sandbox(run_id)
        return unless @config.sandbox_mode == Sandbox::LocalBackend::MODE

        Sandbox::LocalBackend.new(root: @config.sandbox_root, sandbox_bin: @config.sandbox_bin).stop_run(run_id)
      end

      sig { returns(WorkerFactory) }
      def control_factory
        lambda do |client, store|
          Worker.build(client: client, components: Worker.components(config: @config, store: store))
        end
      end

      sig { params(run_input: Contracts::RunInput).returns(Contracts::RunOutcome) }
      def execute(run_input)
        create_run_record(run_input)
        handle = @client.start_workflow(WORKFLOW, run_input.to_h, id: workflow_id(run_input), task_queue: BRAIN_QUEUE,
                                                                  memo: { "run_id" => run_input.run_id })
        @out.puts "started #{handle.id} (run #{run_input.run_id}) on #{BRAIN_QUEUE}"
        waiter = Thread.new { handle.result }
        print_status(handle) while waiter.join(@poll_interval).nil?
        outcome = Contracts::RunOutcome.from_hash(T.cast(waiter.value, T::Hash[String, T.untyped]))
        @out.puts "finished: #{outcome.status} (#{outcome.turns} turns, #{outcome.tool_calls} tool calls, " \
                  "#{Money.format_usd(outcome.spend_usd_micros, places: 4)})"
        @out.puts outcome.summary unless outcome.summary.empty?
        outcome
      end

      # What the gateway does for a real trigger: the run row exists before the workflow
      # starts and names it and its namespace, so a reaper on a shared registry asks
      # Temporal about this run's own workflow (design §8.7). The memo names the owning run,
      # as the gateway's does.
      sig { params(run_input: Contracts::RunInput).void }
      def create_run_record(run_input)
        @store.create_run(Registry::RunRecord.new(
                            run_id: run_input.run_id, agent: run_input.plan.agent,
                            bundle_hash: run_input.plan.bundle_hash, trigger_id: run_input.trigger.id,
                            lineage: run_input.lineage,
                            status: Contracts::RunStatus::PENDING, started_at: run_input.trigger.received_at,
                            workflow_id: workflow_id(run_input), workflow_namespace: @client.namespace
                          ))
      end

      sig { params(handle: Temporalio::Client::WorkflowHandle).void }
      def print_status(handle)
        status = handle.query(STATUS_QUERY)
        @out.puts "status: #{status.is_a?(String) ? status : JSON.generate(status)}"
      rescue Temporalio::Error => e
        @out.puts "status: unavailable (#{e.class.name.to_s.split('::').last})"
      end
    end
  end
end
