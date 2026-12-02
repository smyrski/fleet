# typed: strict
# frozen_string_literal: true

require "fileutils"
require "logger"
require "sorbet-runtime"
require "fleet/appa_identity"
require "fleet/contracts"
require "fleet/sandbox/appa/client"
require "fleet/sandbox/appa/relay"
require "fleet/sandbox/appa/remedy_run"
require "fleet/sandbox/bundle"
require "fleet/sandbox/mcp_clients"
require "fleet/sandbox/outputs"
require "fleet/sandbox/shell"
require "fleet/telemetry"

module Fleet
  module Sandbox
    # The `tool.invoke` activity body (design §8.4, §9). One call:
    #   1. OpenAPPA `tool_call` hook (deny => DENIED with an appa PolicyDecision)
    #   2. YAML gates: shell CliPolicy (deny / require_approval) and catalog approvals
    #   3. idempotency markers on the tmpfs for non-idempotent tools (UNKNOWN_OUTCOME on retry)
    #   4. dispatch by source: mcp / scripts => MCP client pool, shell => Shell; per-tool timeout
    #   5. output cap with the full copy kept for `tool.read_more`
    #   6. OpenAPPA `tool_result` hook (may replace or block the output)
    # `execute_remedy_plan` (source `appa`) skips all of that: the hook client executes the
    # offer on the runtime (Appa::Client#execute_remedy) while this sandbox holds the
    # authority relay, and a consult the gateway answered pending comes back as
    # AWAITING_APPROVAL with the approval's id, for the workflow to wait on.
    class Invoke
      extend T::Sig

      Contracts = Fleet::Contracts
      Status = Fleet::Contracts::ToolStatus

      DEFAULT_MARKERS = "/tmp/fleet/calls"

      sig do
        params(appa: Appa::Client, mcp: McpClients, shell: Shell, outputs: Outputs, relay: T.nilable(Appa::Relay),
               markers_dir: String, logger: Logger).void
      end
      def initialize(appa:, mcp:, shell:, outputs:, relay: nil, markers_dir: DEFAULT_MARKERS, # rubocop:disable Metrics/ParameterLists
                     logger: Logger.new($stderr))
        @appa = appa
        @relay = relay
        @mcp = mcp
        @shell = shell
        @outputs = outputs
        @markers_dir = markers_dir
        @logger = logger
      end

      sig do
        params(input: Contracts::ToolInvokeInput, heartbeat: T.nilable(T.proc.void),
               canceled: T.nilable(T.proc.returns(T::Boolean))).returns(Contracts::ToolInvokeOutput)
      end
      def call(input, heartbeat: nil, canceled: nil)
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        if input.tool.source == AppaIdentity::REMEDY_SOURCE
          output = remedy(input, heartbeat, canceled)
        else
          output = gated(input) { execute(input, heartbeat, canceled) }
          output = @appa.tool_result(input.call, input.tool, output) unless output.status == Status::DENIED
        end
        duration = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round
        Contracts::ToolInvokeOutput.from_hash(output.to_h.merge("duration_ms" => duration))
      end

      private

      # Runs every gate; yields only when the call may execute.
      sig do
        params(input: Contracts::ToolInvokeInput, block: T.proc.returns(Contracts::ToolInvokeOutput))
          .returns(Contracts::ToolInvokeOutput)
      end
      def gated(input, &block)
        decision = @appa.tool_call(input.call, input.tool)
        return denied(decision.to_policy_decision) unless decision.allowed?

        verdict = yaml_verdict(input)
        return denied(verdict) unless verdict.nil?

        key = marker_path(input.idempotency_key)
        if !input.tool.idempotent && File.exist?("#{key}.started") && !File.exist?("#{key}.finished")
          return unknown_outcome(input)
        end

        mark(key, "started") unless input.tool.idempotent
        output = block.call
        mark(key, "finished") unless input.tool.idempotent
        output
      end

      # YAML-side policy: catalog approval defaults and the shell CliPolicy.
      sig { params(input: Contracts::ToolInvokeInput).returns(T.nilable(Contracts::PolicyDecision)) }
      def yaml_verdict(input)
        tool = input.tool
        if tool.source == "shell"
          verdict = @shell.evaluate(command_of(input))
          return yaml_decision("deny", verdict.reason) if verdict.action == "deny"
          if verdict.action == "require_approval" && !input.approved
            return yaml_decision("require_approval",
                                 verdict.reason)
          end
        end
        if tool.requires_approval && !input.approved
          return yaml_decision("require_approval",
                               "#{tool.name} requires approval")
        end

        nil
      end

      sig { params(action: String, reason: String).returns(Contracts::PolicyDecision) }
      def yaml_decision(action, reason)
        Contracts::PolicyDecision.new(action: action, source: "yaml", reason: reason)
      end

      sig { params(decision: Contracts::PolicyDecision).returns(Contracts::ToolInvokeOutput) }
      def denied(decision)
        @logger.info("tool denied (#{decision.source}): #{decision.reason}")
        Contracts::ToolInvokeOutput.new(status: Status::DENIED, content: decision.reason, decision: decision)
      end

      sig { params(input: Contracts::ToolInvokeInput).returns(Contracts::ToolInvokeOutput) }
      def unknown_outcome(input)
        @logger.warn("tool #{input.tool.name} #{input.idempotency_key}: started marker without finished; not re-run")
        Contracts::ToolInvokeOutput.new(status: Status::UNKNOWN_OUTCOME,
                                        content: "#{input.tool.name} was interrupted after it started; " \
                                                 "its side effects are unknown and it was not re-run")
      end

      # ---- execution ---------------------------------------------------------------------

      sig do
        params(input: Contracts::ToolInvokeInput, heartbeat: T.nilable(T.proc.void),
               canceled: T.nilable(T.proc.returns(T::Boolean))).returns(Contracts::ToolInvokeOutput)
      end
      def execute(input, heartbeat, canceled)
        case input.tool.source
        when "shell" then run_shell(input, heartbeat, canceled)
        when "mcp", "scripts" then run_mcp(input, heartbeat, canceled)
        else error_output("unsupported tool source #{input.tool.source.inspect}")
        end
      rescue McpClients::Error, Credentials::Error, Bundle::Error, Shell::Error, IOError, SystemCallError => e
        @logger.warn("tool #{input.tool.name} failed: #{e.class}: #{e.message}")
        error_output("#{e.class}: #{e.message}")
      end

      sig do
        params(input: Contracts::ToolInvokeInput, heartbeat: T.nilable(T.proc.void),
               canceled: T.nilable(T.proc.returns(T::Boolean))).returns(Contracts::ToolInvokeOutput)
      end
      def run_shell(input, heartbeat, canceled)
        run = @shell.run(command_of(input), timeout: input.tool.timeout_seconds, heartbeat: heartbeat,
                                            canceled: canceled)
        text = run.stdout
        text += "\n[stderr]\n#{run.stderr}" unless run.stderr.empty?
        status = if run.timed_out then Status::TIMEOUT
                 elsif run.canceled then Status::ERROR
                 else Status::OK
                 end
        capped(input, text, status: status, exit_code: run.exit_code)
      end

      sig do
        params(input: Contracts::ToolInvokeInput, heartbeat: T.nilable(T.proc.void),
               canceled: T.nilable(T.proc.returns(T::Boolean))).returns(Contracts::ToolInvokeOutput)
      end
      def run_mcp(input, heartbeat, canceled)
        tool = input.tool
        server = tool.source == "scripts" ? Bundle::SCRIPTS_SERVER : tool.server.to_s
        raise McpClients::Error, "tool #{tool.name} names no MCP server" if server.empty?

        name = tool.name.delete_prefix("#{server}__")
        arguments = input.call.arguments.merge(tool.pinned_arguments)
        call = lambda do
          @mcp.call(server, name, arguments, call_id: input.call.id, approval_token: input.approval_token,
                                             idempotency_key: input.idempotency_key)
        end
        text = with_timeout(tool.timeout_seconds, heartbeat, canceled, call)
        if text.nil?
          return capped(input, "#{tool.name} timed out after #{tool.timeout_seconds}s",
                        status: Status::TIMEOUT)
        end

        capped(input, text, status: Status::OK)
      end

      # `execute_remedy_plan`: the runtime executes the offer the model chose (step 1 is the
      # vouch, not a policy gate, so neither the gates nor the result hook apply). An
      # authority consult inside it is answered at once (a person's wait is the workflow's),
      # but it still runs on a thread that heartbeats, like any tool.
      sig do
        params(input: Contracts::ToolInvokeInput, heartbeat: T.nilable(T.proc.void),
               canceled: T.nilable(T.proc.returns(T::Boolean))).returns(Contracts::ToolInvokeOutput)
      end
      def remedy(input, heartbeat, canceled)
        tool = input.tool
        output = with_timeout(tool.timeout_seconds, heartbeat, canceled, -> { execute_remedy(input) })
        message = "#{tool.name} gave no answer within #{tool.timeout_seconds}s"
        output || Contracts::ToolInvokeOutput.new(status: Status::TIMEOUT, content: message)
      end

      # Appa::RemedyRun holds the relay while the remedy runs; another sandbox holding the
      # shared local relay port fails the remedy rather than relaying another run's consult.
      sig { params(input: Contracts::ToolInvokeInput).returns(Contracts::ToolInvokeOutput) }
      def execute_remedy(input)
        Appa::RemedyRun.new(client: @appa, relay: @relay, logger: @logger).call(input)
      rescue Appa::Relay::Busy => e
        error_output(e.message)
      end

      # Runs the block on a thread so the activity can heartbeat and honor cancellation while
      # an MCP call is in flight. Returns nil on timeout or cancel.
      sig do
        params(seconds: Integer, heartbeat: T.nilable(T.proc.void), canceled: T.nilable(T.proc.returns(T::Boolean)),
               task: T.proc.returns(T.untyped)).returns(T.untyped)
      end
      def with_timeout(seconds, heartbeat, canceled, task)
        traced = Telemetry.carry(task) # the tool's spans stay in the call's trace
        worker = Thread.new { traced.call }
        worker.report_on_exception = false
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
        until worker.join(1)
          heartbeat&.call
          if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline || canceled&.call
            worker.kill
            return nil
          end
        end
        worker.value
      end

      sig do
        params(input: Contracts::ToolInvokeInput, text: String, status: String, exit_code: T.nilable(Integer))
          .returns(Contracts::ToolInvokeOutput)
      end
      def capped(input, text, status:, exit_code: nil)
        stored = @outputs.store(call_id(input), text, input.tool.max_output_bytes)
        Contracts::ToolInvokeOutput.new(status: status, content: stored.content, content_ref: stored.content_ref,
                                        total_bytes: stored.total_bytes, exit_code: exit_code)
      end

      sig { params(message: String).returns(Contracts::ToolInvokeOutput) }
      def error_output(message)
        Contracts::ToolInvokeOutput.new(status: Status::ERROR, content: message, total_bytes: message.bytesize)
      end

      sig { params(input: Contracts::ToolInvokeInput).returns(String) }
      def command_of(input)
        input.call.arguments["command"].to_s
      end

      sig { params(input: Contracts::ToolInvokeInput).returns(String) }
      def call_id(input)
        "#{input.run_id}_#{input.turn}_#{input.call.id}".gsub(/[^\w.-]/, "_")
      end

      sig { params(key: String).returns(String) }
      def marker_path(key)
        File.join(@markers_dir, key.gsub(/[^\w.-]/, "_"))
      end

      sig { params(key: String, state: String).void }
      def mark(key, state)
        FileUtils.mkdir_p(@markers_dir)
        File.write("#{key}.#{state}", Time.now.utc.iso8601)
      end
    end
  end
end
