# typed: false
# frozen_string_literal: true

# Phase 0 coverage spike for the Temporal Ruby SDK. Exercises every SDK feature the design
# relies on against a running server (default: localhost:7233, namespace "default") and
# prints a table. Exit 1 if any required feature fails. Results go into ADR-0006.

require "bundler/setup"
require "securerandom"
require "open3"
require "temporalio/client"
require "temporalio/worker"
require_relative "workflows"
require_relative "codec"

module Spike
  class Runner
    ADDRESS = ENV.fetch("TEMPORAL_ADDRESS", "localhost:7233")
    NAMESPACE = ENV.fetch("TEMPORAL_NAMESPACE", "default")
    QUEUE = "fleet-spike-#{SecureRandom.hex(4)}".freeze
    SANDBOX_QUEUE = "sandbox-#{SecureRandom.hex(4)}".freeze
    VERSIONED_QUEUE = "fleet-spike-versioned-#{SecureRandom.hex(4)}".freeze
    DEPLOYMENT = "fleet-spike-#{SecureRandom.hex(4)}".freeze

    def initialize
      @results = []
      @plain = Temporalio::Client.connect(ADDRESS, NAMESPACE)
      @codec_client = Temporalio::Client.connect(
        ADDRESS, NAMESPACE,
        data_converter: Temporalio::Converters::DataConverter.new(payload_codec: WrapCodec.new)
      )
    end

    def run
      main = Temporalio::Worker.new(
        client: @plain, task_queue: QUEUE,
        workflows: [HandlersWorkflow, ParentWorkflow, EchoChildWorkflow, LongChildWorkflow,
                    ContinueAsNewWorkflow, PatchedWorkflow, EchoWorkflow, CancelActivityWorkflow,
                    RoutedWorkflow],
        activities: [HeartbeatActivity]
      )
      sandbox = Temporalio::Worker.new(client: @plain, task_queue: SANDBOX_QUEUE,
                                       activities: [SandboxActivity])
      codec_worker = Temporalio::Worker.new(
        client: @codec_client, task_queue: "#{QUEUE}-codec", workflows: [EchoWorkflow],
        # Required when a codec is set and workflows run on threads (the default) rather than fibers.
        workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
      )

      Temporalio::Worker.run_all(main, sandbox, codec_worker) do
        check("signals + queries") { signals_and_queries }
        check("updates + validator") { updates }
        check("child workflow result") { child_result }
        check("parent close policy TERMINATE") { parent_close_policy }
        check("continue-as-new + signal carry-over") { continue_as_new }
        check("patched() code versioning") { patched }
        check("custom payload codec") { codec }
        check("activity heartbeat + cancellation") { heartbeat_cancel }
        check("per-run task queue routing") { routing }
        check("schedules") { schedules }
        check("worker deployment versioning", required: false) { deployment_versioning }
      end
      report
    end

    # ---- checks -----------------------------------------------------------------------

    def signals_and_queries
      h = @plain.start_workflow(HandlersWorkflow, id: wid, task_queue: QUEUE)
      h.signal(HandlersWorkflow.record, "a")
      h.signal(HandlersWorkflow.record, "b")
      q = h.query(HandlersWorkflow.events)
      h.signal(HandlersWorkflow.finish)
      r = h.result
      raise "query saw #{q.inspect}" unless q == %w[signal:a signal:b]
      raise "result #{r.inspect}" unless r == %w[signal:a signal:b]

      "query mid-run and final result both correct"
    end

    def updates
      h = @plain.start_workflow(HandlersWorkflow, id: wid, task_queue: QUEUE)
      n = h.execute_update(HandlersWorkflow.add, "x")
      raise "update returned #{n.inspect}" unless n == 1

      rejected = begin
        h.execute_update(HandlersWorkflow.add, "")
        false
      rescue Temporalio::Error::WorkflowUpdateFailedError => e
        e.cause.message.include?("blank")
      end
      raise "validator did not reject blank event" unless rejected

      h.signal(HandlersWorkflow.finish)
      "update returned value; validator rejected bad input with #{h.result.inspect}"
    end

    def child_result
      long_id = wid
      h = @plain.start_workflow(ParentWorkflow, long_id, id: wid, task_queue: QUEUE)
      wait_until { h.query(ParentWorkflow.child_result) }
      r = h.query(ParentWorkflow.child_result)
      h.terminate("spike done")
      raise "child result #{r.inspect}" unless r == "child:hi"

      "execute_child_workflow returned #{r}"
    end

    def parent_close_policy
      long_id = wid
      h = @plain.start_workflow(ParentWorkflow, long_id, id: wid, task_queue: QUEUE)
      child = @plain.workflow_handle(long_id)
      wait_until { status_of(child) == Temporalio::Client::WorkflowExecutionStatus::RUNNING }
      h.terminate("spike: kill the tree")
      wait_until { status_of(child) == Temporalio::Client::WorkflowExecutionStatus::TERMINATED }
      "terminating the parent terminated the long-running child"
    end

    def continue_as_new
      h = @plain.start_workflow(ContinueAsNewWorkflow, { "total" => 0, "runs" => [], "target" => 4 },
                                id: wid, task_queue: QUEUE)
      4.times do
        h.signal(ContinueAsNewWorkflow.tick)
        sleep 0.4
      end
      r = h.result
      raise "lost signals across continue-as-new: #{r.inspect}" unless r["total"] == 4
      raise "expected multiple runs, got #{r['runs'].size}" unless r["runs"].size >= 2

      "#{r['total']} ticks across #{r['runs'].size} runs, no loss; history_length=#{r['history_length']}"
    end

    def patched
      h = @plain.start_workflow(PatchedWorkflow, id: wid, task_queue: QUEUE)
      r = h.result
      marker = h.fetch_history.events.any? { |e| e.event_type == :EVENT_TYPE_MARKER_RECORDED }
      raise "patched returned #{r}" unless r == "v2"
      raise "no patch marker in history" unless marker

      "patched() took new branch and recorded a marker"
    end

    def codec
      id = wid
      h = @codec_client.start_workflow(EchoWorkflow, "secret-value", id: id, task_queue: "#{QUEUE}-codec")
      r = h.result
      raise "round trip #{r.inspect}" unless r == "echo:secret-value"

      raw = @plain.workflow_handle(id).fetch_history
      started = raw.events.find { |e| e.event_type == :EVENT_TYPE_WORKFLOW_EXECUTION_STARTED }
      payload = started.workflow_execution_started_event_attributes.input.payloads.first
      enc = payload.metadata["encoding"]
      raise "history payload not wrapped: #{enc}" unless enc == WrapCodec::ENCODING
      raise "plaintext leaked into history" if payload.data.include?("secret-value")

      "result round-tripped; history payload encoding=#{enc}, plaintext absent"
    end

    def heartbeat_cancel
      h = @plain.start_workflow(CancelActivityWorkflow, id: wid, task_queue: QUEUE)
      sleep 1.5
      h.cancel
      r = h.result
      # The activity's own message is replaced by the canonical cancel failure on the way back,
      # so the proof is WAIT_CANCELLATION_COMPLETED returning only after the activity acknowledged.
      raise "unexpected: #{r}" unless r == "activity reported: Canceled"

      "#{r}; workflow waited for the activity to acknowledge via heartbeat before completing"
    end

    def routing
      h = @plain.start_workflow(RoutedWorkflow, SANDBOX_QUEUE, id: wid, task_queue: QUEUE)
      r = h.result
      raise "ran on wrong queue: #{r}" unless r == "#{SANDBOX_QUEUE}:ok"

      "activity executed on #{SANDBOX_QUEUE} while workflow stayed on #{QUEUE}"
    end

    def schedules
      sid = "fleet-spike-sched-#{SecureRandom.hex(4)}"
      handle = @plain.create_schedule(
        sid,
        Temporalio::Client::Schedule.new(
          action: Temporalio::Client::Schedule::Action::StartWorkflow.new(
            EchoWorkflow, "scheduled", id: "#{sid}-wf", task_queue: QUEUE
          ),
          spec: Temporalio::Client::Schedule::Spec.new(
            intervals: [Temporalio::Client::Schedule::Spec::Interval.new(every: 3600)]
          )
        ),
        trigger_immediately: true
      )
      begin
        wait_until { handle.describe.info.num_actions.positive? }
        desc = handle.describe
        "schedule created, triggered immediately, #{desc.info.num_actions} action(s) recorded, deleted"
      ensure
        handle.delete
      end
    end

    def deployment_versioning
      version = Temporalio::WorkerDeploymentVersion.new(deployment_name: DEPLOYMENT, build_id: "v1")
      worker = Temporalio::Worker.new(
        client: @plain, task_queue: VERSIONED_QUEUE, workflows: [VersionedWorkflow],
        deployment_options: Temporalio::Worker::DeploymentOptions.new(
          version: version, use_worker_versioning: true,
          default_versioning_behavior: Temporalio::VersioningBehavior::PINNED
        )
      )
      worker.run do
        out, st = Open3.capture2e("temporal", "worker", "deployment", "set-current-version",
                                  "--deployment-name", DEPLOYMENT, "--build-id", "v1",
                                  "--address", ADDRESS, "--namespace", NAMESPACE, "--yes")
        raise "set-current-version failed: #{out.lines.last}" unless st.success?

        h = @plain.start_workflow(VersionedWorkflow, id: wid, task_queue: VERSIONED_QUEUE)
        r = h.result
        raise "workflow did not see a deployment version: #{r}" unless r == "#{DEPLOYMENT}.v1"

        "worker ran as #{r} with PINNED behavior"
      end
    end

    # ---- plumbing ---------------------------------------------------------------------

    def check(name, required: true)
      t = Time.zone.now
      note = yield
      @results << [name, :pass, note, Time.zone.now - t]
    rescue StandardError => e
      status = required ? :fail : :unsupported
      @results << [name, status, "#{e.class}: #{e.message.lines.first&.strip}", Time.zone.now - t]
    end

    def wait_until(timeout: 20)
      deadline = Time.zone.now + timeout
      loop do
        return if yield
        raise "timed out waiting" if Time.zone.now > deadline

        sleep 0.25
      end
    end

    def wid
      "fleet-spike-#{SecureRandom.hex(6)}"
    end

    def status_of(handle)
      handle.describe.status
    rescue Temporalio::Error::RPCError
      nil # not started yet
    end

    def report
      puts "\nTemporal Ruby SDK #{Temporalio::VERSION} coverage against #{ADDRESS}/#{NAMESPACE}\n\n"
      @results.each do |name, status, note, secs|
        puts format("  %-38s %-12s %5.1fs  %s", name, status.to_s.upcase, secs, note)
      end
      failed = @results.count { |_, s, _, _| s == :fail }
      puts "\n#{@results.size - failed}/#{@results.size} passed"
      failed.zero? ? 0 : 1
    end
  end
end

exit Spike::Runner.new.run if $PROGRAM_NAME == __FILE__
