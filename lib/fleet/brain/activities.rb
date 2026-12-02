# typed: strict
# frozen_string_literal: true

require "digest"
require "json"
require "time"
require "temporalio/activity"
require "temporalio/error"
require "fleet/contracts"
require "fleet/registry"
require "fleet/taint"
require "fleet/telemetry/gen_ai"
require "fleet/workflows/activity_catalog"
require "fleet/workflows/payloads"
require "fleet/brain/model_router"
require "fleet/brain/pricing"
require "fleet/brain/prompt_layout"
require "fleet/brain/stream_writer"

module Fleet
  module Brain
    # Brain-queue activities (design §8.4). Each one is a small class with the registry
    # injected; payloads are string-keyed hashes that round-trip through the contracts.
    module Activities
      extend T::Sig

      Catalog = Workflows::ActivityCatalog
      Payloads = Workflows::Payloads
      Clock = T.type_alias { T.proc.returns(Time) }
      Kind = Registry::StreamKind

      DEFAULT_CLOCK = T.let(-> { Time.now.utc }, Clock)

      # Shared registry/clock plumbing for every brain activity.
      class Base < Temporalio::Activity::Definition
        extend T::Sig

        sig { params(registry: Registry::Store, clock: Clock).void }
        def initialize(registry:, clock: DEFAULT_CLOCK)
          super()
          @registry = registry
          @clock = clock
        end

        private

        sig { returns(String) }
        def now
          @clock.call.iso8601
        end

        sig { returns(Integer) }
        def now_ms
          time = @clock.call
          (time.to_i * 1000) + (time.nsec / 1_000_000)
        end

        # Appends workflow-side events to the run's stream (design §17). Each carries a dedupe
        # key, so a retried activity does not write it twice.
        sig { params(run_id: String, events: T::Array[Registry::NewStreamEvent]).void }
        def stream(run_id, events)
          @registry.streams.append(run_id, events, now_ms: now_ms) unless events.empty?
        end

        sig { params(message: String).returns(Temporalio::Error::ApplicationError) }
        def non_retryable(message)
          Temporalio::Error::ApplicationError.new(message, type: "FleetBrainError", non_retryable: true)
        end

        sig { params(run_id: String).returns(Integer) }
        def epoch_for(run_id)
          @registry.get_run(run_id)&.epoch || 0
        end

        sig { params(run_id: String, epoch: Integer).returns(Integer) }
        def next_seq(run_id, epoch)
          (@registry.messages(run_id, epoch: epoch).map(&:seq).max || -1) + 1
        end

        sig do
          params(run_id: String, epoch: Integer, seq: Integer, entry: Payloads::TranscriptEntry).void
        end
        def append(run_id, epoch, seq, entry)
          @registry.append_message(Registry::MessageRecord.new(
                                     id: entry.id, run_id: run_id, epoch: epoch, seq: seq, role: entry.role,
                                     content: entry.content, tool_calls: entry.tool_calls,
                                     tool_call_id: entry.tool_call_id, content_ref: entry.content_ref,
                                     created_at: now
                                   ))
        end
      end

      # llm.complete: one raw model completion over the run's transcript with the cached
      # prompt layout; appends the assistant message, records cost, returns the tool calls
      # for the workflow to dispatch. The completion streams into the run's stream
      # (StreamWriter) while a Ticker flushes pending text and heartbeats the activity, so a
      # brain that dies mid-call is retried after the heartbeat timeout and its retry marks
      # the partial output abandoned.
      class LlmComplete < Base
        activity_name Catalog::LLM_COMPLETE

        HEARTBEAT_MS = 5_000
        # What turn_completed carries of the output (the stream's copy of the turn).
        COMPLETED_FIELDS = %w[message_id text tool_calls usage model_used provider cost_usd_micros stop_reason].freeze

        sig do
          params(registry: Registry::Store, router: ModelRouter, clock: Clock,
                 price_table: T.nilable(T::Hash[String, Pricing::Rates]), tick_ms: Integer, heartbeat_ms: Integer,
                 logger: Logger).void
        end
        def initialize(registry:, router:, clock: DEFAULT_CLOCK, price_table: nil, tick_ms: StreamWriter::FLUSH_MS, # rubocop:disable Metrics/ParameterLists
                       heartbeat_ms: HEARTBEAT_MS, logger: Logger.new($stderr))
          super(registry: registry, clock: clock)
          @router = router
          @price_table = T.let(price_table || router.models.prices, T::Hash[String, Pricing::Rates])
          @tick_ms = tick_ms
          @heartbeat_ms = heartbeat_ms
          @logger = logger
        end

        sig { params(payload: T::Hash[String, T.untyped]).returns(T::Hash[String, T.untyped]) }
        def execute(payload)
          input = Contracts::LlmCompleteInput.from_hash(payload)
          output = Telemetry::GenAi.chat(input) do |span|
            streamed(input) { |writer| completion(input, writer) }.tap { |out| Telemetry::GenAi.completed(span, out) }
          end
          output.to_h
        end

        private

        # Runs the completion with its stream writer and ticker; a failure abandons what the
        # attempt streamed (a retry, or the run's failure, follows).
        sig do
          params(input: Contracts::LlmCompleteInput,
                 blk: T.proc.params(writer: StreamWriter).returns(Contracts::LlmCompleteOutput))
            .returns(Contracts::LlmCompleteOutput)
        end
        def streamed(input, &blk)
          context = Temporalio::Activity::Context.current_or_nil
          writer = stream_writer(input, context&.info)
          writer.open
          ticker = Ticker.new(interval_ms: @tick_ms, heartbeat_ms: @heartbeat_ms, tick: -> { writer.tick },
                              heartbeat: -> { context&.heartbeat }).start
          begin
            blk.call(writer)
          rescue StandardError => e
            writer.abandon("#{e.class}: #{e.message}"[0, 500].to_s)
            raise
          ensure
            ticker.stop
          end
        end

        # The attempt id is the Temporal activity's: `<workflow run id>:<activity id>:<attempt>`.
        sig do
          params(input: Contracts::LlmCompleteInput, info: T.nilable(Temporalio::Activity::Info)).returns(StreamWriter)
        end
        def stream_writer(input, info)
          base = info ? "#{info.workflow_run_id}:#{info.activity_id}" : "local:#{input.run_id}:#{input.turn}"
          number = info&.attempt || 1
          StreamWriter.new(streams: @registry.streams, run_id: input.run_id, turn: input.turn,
                           attempt: "#{base}:#{number}", previous: number > 1 ? "#{base}:#{number - 1}" : nil,
                           logger: @logger)
        end

        sig do
          params(input: Contracts::LlmCompleteInput, writer: StreamWriter).returns(Contracts::LlmCompleteOutput)
        end
        def completion(input, writer)
          run = @registry.get_run(input.run_id)
          epoch = run&.epoch || 0
          result = complete(input, run, @registry.messages(input.run_id, epoch: epoch), writer)
          usage = usage_from(result.message)
          cost = price(result, usage)
          calls = tool_calls_from(input, result.message)
          message_id = append_assistant(input, epoch, result.message.content.to_s, calls)
          record_cost(input, run, result, usage, cost)
          output(result, message_id, calls, usage, cost).tap do |out|
            writer.completed(out.to_h.slice(*COMPLETED_FIELDS))
          end
        end

        sig do
          params(result: ModelRouter::Result, message_id: String, calls: T::Array[Contracts::ToolCall],
                 usage: Contracts::Usage, cost: Integer).returns(Contracts::LlmCompleteOutput)
        end
        def output(result, message_id, calls, usage, cost)
          Contracts::LlmCompleteOutput.new(
            message_id: message_id, text: result.message.content.to_s, tool_calls: calls, usage: usage,
            model_used: result.model, provider: result.provider, cost_usd_micros: cost,
            stop_reason: calls.empty? ? "end_turn" : "tool_use", context_window: result.info.context_window&.to_i
          )
        end

        sig { params(result: ModelRouter::Result, usage: Contracts::Usage).returns(Integer) }
        def price(result, usage)
          rates = Pricing.rates_for(provider: result.provider, model: result.model, info: result.info,
                                    table: @price_table)
          Pricing.cost_micros(usage: usage, rates: rates)
        end

        sig do
          params(input: Contracts::LlmCompleteInput, epoch: Integer, text: String,
                 calls: T::Array[Contracts::ToolCall]).returns(String)
        end
        def append_assistant(input, epoch, text, calls)
          message_id = "#{input.run_id}:#{input.turn}:assistant"
          append(input.run_id, epoch, next_seq(input.run_id, epoch),
                 Payloads::TranscriptEntry.new(id: message_id, role: "assistant", content: text, tool_calls: calls))
          message_id
        end

        # The router lays the request out per candidate, with the cache markers that
        # provider takes, so a fallback to another provider gets its own layout. A final
        # turn sends the same tools with tool_choice none rather than dropping them: the
        # tool definitions are part of the cached prefix, and Anthropic and Bedrock reject
        # a transcript with tool calls and no tool definitions.
        sig do
          params(input: Contracts::LlmCompleteInput, run: T.nilable(Registry::RunRecord),
                 transcript: T::Array[Registry::MessageRecord], writer: StreamWriter).returns(ModelRouter::Result)
        end
        def complete(input, run, transcript, writer)
          @router.complete(spec: input.model, listener: writer) do |markers|
            layout = PromptLayout.new(markers: markers)
            ModelRouter::Request.new(messages: layout.messages(transcript, trailer: trailer(input)),
                                     tools: layout.tools(input.tools),
                                     tool_choice: input.no_tools_final_turn ? :none : nil, cache_key: cache_key(run))
          end
        rescue ModelRouter::RoutingError => e
          type = e.is_a?(ModelRouter::ContextLengthError) ? Catalog::CONTEXT_LENGTH_ERROR : "ModelRoutingError"
          raise Temporalio::Error::ApplicationError.new(e.message, type: type, non_retryable: !e.retryable)
        end

        # Runs of one agent version share the system prompt and tools, so they share a key.
        sig { params(run: T.nilable(Registry::RunRecord)).returns(T.nilable(String)) }
        def cache_key(run)
          return nil if run.nil?

          "fleet-#{Digest::SHA256.hexdigest("#{run.agent.team}/#{run.agent.name}@#{run.bundle_hash}")[0, 32]}"
        end

        # Volatile per-call context lives here, never in the cached prefix.
        sig { params(input: Contracts::LlmCompleteInput).returns(String) }
        def trailer(input)
          lines = ["Run context: run_id=#{input.run_id}, turn=#{input.turn}, " \
                   "budget remaining=#{Money.format_usd(input.budget_remaining_usd_micros)}."]
          lines << if input.no_tools_final_turn
                     "Tools are disabled for this final turn. Write your final summary now."
                   else
                     "Call the finish tool when the task is complete."
                   end
          lines.join("\n")
        end

        sig { params(message: RubyLLM::Message).returns(Contracts::Usage) }
        def usage_from(message)
          Contracts::Usage.new(
            input_tokens: message.input_tokens.to_i, output_tokens: message.output_tokens.to_i,
            cached_tokens: message.cached_tokens.to_i, cache_creation_tokens: message.cache_creation_tokens.to_i
          )
        end

        # A final turn keeps the tools in the request for the cached prefix; a call the
        # model makes anyway (Bedrock has no tool_choice none) is dropped.
        sig do
          params(input: Contracts::LlmCompleteInput, message: RubyLLM::Message).returns(T::Array[Contracts::ToolCall])
        end
        def tool_calls_from(input, message)
          return [] if input.no_tools_final_turn

          (message.tool_calls || {}).values.map do |call|
            arguments = call.arguments.is_a?(Hash) ? call.arguments.transform_keys(&:to_s) : {}
            Contracts::ToolCall.new(id: call.id.to_s, name: call.name.to_s, arguments: arguments)
          end
        end

        sig do
          params(input: Contracts::LlmCompleteInput, run: T.nilable(Registry::RunRecord), result: ModelRouter::Result,
                 usage: Contracts::Usage, cost: Integer).void
        end
        def record_cost(input, run, result, usage, cost)
          agent = run&.agent || Contracts::AgentRef.new(team: "unknown", name: "unknown")
          @registry.record_cost(Registry::CostRecord.new(
                                  run_id: input.run_id, turn: input.turn, agent: agent,
                                  root_run_id: run&.lineage&.root_run_id || input.run_id, provider: result.provider,
                                  model: result.model, usage: usage, cost_usd_micros: cost,
                                  latency_ms: result.latency_ms, created_at: now
                                ))
        end
      end

      # transcript.init: the system prompt and the first user message built from the trigger,
      # and the taint the run starts with as its `taint.start` audit event (ADR-0012).
      class TranscriptInit < Base
        activity_name Catalog::TRANSCRIPT_INIT

        sig { params(payload: T::Hash[String, T.untyped]).returns(T::Hash[String, T.untyped]) }
        def execute(payload)
          input = Payloads::TranscriptInitInput.from_hash(payload)
          epoch = epoch_for(input.run_id)
          system = Payloads::TranscriptEntry.new(id: "#{input.run_id}:system", role: "system",
                                                 content: input.system_prompt)
          first = Payloads::TranscriptEntry.new(id: "#{input.run_id}:trigger", role: "user",
                                                content: first_message(input))
          append(input.run_id, epoch, 0, system)
          append(input.run_id, epoch, 1, first)
          record_taint(input)
          {}
        end

        private

        # Once per run: a retried activity finds the event already there. Nothing for a run
        # that starts trusted (a plan built before runs started untrusted).
        sig { params(input: Payloads::TranscriptInitInput).void }
        def record_taint(input)
          return if input.trust.nil?
          return if @registry.audit_for_run(input.run_id).any? { |e| e.kind == Taint::START_AUDIT }

          trigger = input.trigger
          @registry.record_audit(Registry::AuditEvent.new(
                                   run_id: input.run_id, kind: Taint::START_AUDIT, actor: "platform", created_at: now,
                                   detail: { "trust" => input.trust, "tainted_by" => input.tainted_by,
                                             "source" => trigger.source, "event_id" => trigger.id }
                                 ))
        end

        sig { params(input: Payloads::TranscriptInitInput).returns(String) }
        def first_message(input)
          parts = []
          parts << "Task: #{input.task}" if input.task
          parts << "Trigger source: #{input.trigger.source} (event #{input.trigger.id}, caller " \
                   "#{input.trigger.caller.type}:#{input.trigger.caller.id})"
          parts << "Trigger payload:\n```json\n#{JSON.pretty_generate(input.trigger.payload)}\n```"
          parts << "Skills available via load_skill: #{input.skills.map(&:name).join(', ')}" if input.skills.any?
          parts.join("\n\n")
        end
      end

      # transcript.append: tool results and human messages produced by the workflow.
      class TranscriptAppend < Base
        activity_name Catalog::TRANSCRIPT_APPEND

        sig { params(payload: T::Hash[String, T.untyped]).returns(T::Hash[String, T.untyped]) }
        def execute(payload)
          input = Payloads::TranscriptAppendInput.from_hash(payload)
          epoch = epoch_for(input.run_id)
          seq = next_seq(input.run_id, epoch)
          input.entries.each_with_index { |entry, index| append(input.run_id, epoch, seq + index, entry) }
          {}
        end
      end

      # transcript.load_skill: reads a skill file from an extracted bundle on local disk.
      class TranscriptLoadSkill < Base
        activity_name Catalog::TRANSCRIPT_LOAD_SKILL

        FILE_SCHEME = "file://"

        sig { params(payload: T::Hash[String, T.untyped]).returns(T::Hash[String, T.untyped]) }
        def execute(payload)
          input = Payloads::LoadSkillInput.from_hash(payload)
          unless input.bundle_uri.start_with?(FILE_SCHEME)
            raise non_retryable("skills can only be loaded from an extracted file:// bundle (got #{input.bundle_uri})")
          end

          root = File.expand_path(input.bundle_uri.delete_prefix(FILE_SCHEME))
          path = File.expand_path(input.skill.path, root)
          raise non_retryable("skill path #{input.skill.path} escapes the bundle") unless path.start_with?("#{root}/")
          raise non_retryable("skill file #{input.skill.path} not found in bundle") unless File.file?(path)

          Payloads::TextOutput.new(content: File.read(path)).to_h
        end
      end

      # memory.get / memory.set: KV memory scoped per agent. Values are blobs; every write is
      # an audit event under the memory key, which doubles as the lookup index.
      class MemoryGet < Base
        activity_name Catalog::MEMORY_GET

        sig { params(payload: T::Hash[String, T.untyped]).returns(T::Hash[String, T.untyped]) }
        def execute(payload)
          input = Payloads::MemoryInput.from_hash(payload)
          event = @registry.audit_for_run(memory_key(input)).reverse.find { |e| e.kind == "memory_set" }
          value = event && @registry.get_blob(event.detail["ref"].to_s)
          Payloads::TextOutput.new(content: value.to_s, found: !value.nil?).to_h
        end
      end

      class MemorySet < Base
        activity_name Catalog::MEMORY_SET

        sig { params(payload: T::Hash[String, T.untyped]).returns(T::Hash[String, T.untyped]) }
        def execute(payload)
          input = Payloads::MemoryInput.from_hash(payload)
          ref = @registry.put_blob(input.value.to_s, content_type: "text/plain")
          detail = { "key" => input.key, "ref" => ref, "bytes" => input.value.to_s.bytesize }
          @registry.record_audit(Registry::AuditEvent.new(run_id: memory_key(input), kind: "memory_set",
                                                          actor: input.run_id, detail: detail, created_at: now))
          @registry.record_audit(Registry::AuditEvent.new(run_id: input.run_id, kind: "memory_write", actor: "agent",
                                                          detail: detail, created_at: now))
          Payloads::TextOutput.new(content: "stored #{input.key.inspect} (#{detail['bytes']} bytes)").to_h
        end
      end

      class Base
        private

        sig { params(input: Payloads::MemoryInput).returns(String) }
        def memory_key(input)
          "memory:#{input.agent}:#{input.key}"
        end
      end

      # findings.record: one report_findings version (design §9.5). Stored idempotently on
      # the call's key, announced on the run's stream (`findings_updated`, with the whole
      # findings so the page needs no extra read) and audited once.
      class FindingsRecord < Base
        activity_name Catalog::FINDINGS_RECORD

        sig { params(payload: T::Hash[String, T.untyped]).returns(T::Hash[String, T.untyped]) }
        def execute(payload)
          input = Payloads::FindingsInput.from_hash(payload)
          known = @registry.streams.findings(input.run_id).any? { |r| r.idempotency_key == input.idempotency_key }
          record = @registry.streams.record_findings(run_id: input.run_id, idempotency_key: input.idempotency_key,
                                                     findings: input.findings, turn: input.turn,
                                                     tool_call_id: input.tool_call_id, created_at: now)
          stream(input.run_id, [Registry::NewStreamEvent.new(
            kind: Kind::FINDINGS_UPDATED, dedupe_key: "findings:#{record.idempotency_key}",
            payload: { "version" => record.version, "turn" => record.turn, "tool_call_id" => record.tool_call_id,
                       "findings" => record.findings }
          )])
          audit(record) unless known
          { "version" => record.version,
            "content" => "Findings recorded (version #{record.version}). Call report_findings again as you " \
                         "learn more." }
        end

        private

        sig { params(record: Registry::FindingsRecord).void }
        def audit(record)
          findings = record.findings
          detail = { "version" => record.version, "status" => findings["status"], "tool_call_id" => record.tool_call_id,
                     "root_cause" => findings.dig("root_cause", "statement"),
                     "hypotheses" => Array(findings["hypotheses"]).size,
                     "action_items" => Array(findings["action_items"]).size }
          @registry.record_audit(Registry::AuditEvent.new(run_id: record.run_id, kind: "findings_reported",
                                                          actor: "agent", detail: detail, created_at: now))
        end
      end

      # registry.update_run: status and counters; stamps finished_at on terminal statuses.
      # A terminal status also settles the run's quota reservation to the spend in the cost
      # ledger, subagents included (design §13); a retry rewrites the same number.
      class RegistryUpdateRun < Base
        activity_name Catalog::REGISTRY_UPDATE_RUN

        TERMINAL = T.let(
          [Contracts::RunStatus::SUCCEEDED, Contracts::RunStatus::FAILED, Contracts::RunStatus::CANCELED,
           Contracts::RunStatus::BUDGET_EXHAUSTED].freeze, T::Array[String]
        )

        sig { params(payload: T::Hash[String, T.untyped]).returns(T::Hash[String, T.untyped]) }
        def execute(payload)
          input = Payloads::UpdateRunInput.from_hash(payload)
          changes = input.changes.transform_keys(&:to_sym)
          terminal = TERMINAL.include?(changes[:status].to_s)
          changes[:finished_at] ||= now if terminal
          # Before the row: the run page's stream ends once it reads a terminal status, so
          # the status event must already be in the log by then.
          stream(input.run_id, [status_event(changes)]) if changes.key?(:status)
          @registry.update_run(input.run_id, changes)
          if terminal
            @registry.settle_quota(run_id: input.run_id,
                                   actual_usd_micros: @registry.spend_for_run(input.run_id))
          end
          {}
        rescue KeyError => e
          raise non_retryable(e.message)
        end

        private

        # Keyed by the activity (its retries share it); outside an activity, never deduplicated.
        sig { params(changes: T::Hash[Symbol, T.untyped]).returns(Registry::NewStreamEvent) }
        def status_event(changes)
          info = Temporalio::Activity::Context.current_or_nil&.info
          payload = T.let({ "status" => changes[:status].to_s }, T::Hash[String, T.untyped])
          summary = changes[:outcome]
          payload["outcome"] = summary if summary.is_a?(Hash)
          Registry::NewStreamEvent.new(kind: Kind::RUN_STATUS, payload: payload,
                                       dedupe_key: info && "status:#{info.workflow_run_id}:#{info.activity_id}")
        end
      end

      # registry.record_audit
      class RegistryRecordAudit < Base
        activity_name Catalog::REGISTRY_RECORD_AUDIT

        sig { params(payload: T::Hash[String, T.untyped]).returns(T::Hash[String, T.untyped]) }
        def execute(payload)
          input = Payloads::RecordAuditInput.from_hash(payload)
          @registry.record_audit(Registry::AuditEvent.new(run_id: input.run_id, kind: input.kind, actor: input.actor,
                                                          detail: input.detail, created_at: now))
          {}
        end
      end

      # registry.record_tool_calls: the workflow's tool-call records (design §8.4), upserted by
      # idempotency key with the first write's timestamp kept. A call's first final record
      # (finished, denied, failed) is also an audit event with its arguments and result hash
      # (design §16); a retry finds the record already final and does not audit it twice.
      class RegistryRecordToolCalls < Base
        activity_name Catalog::REGISTRY_RECORD_TOOL_CALLS

        Status = Payloads::ToolCallStatus

        sig { params(payload: T::Hash[String, T.untyped]).returns(T::Hash[String, T.untyped]) }
        def execute(payload)
          input = Payloads::RecordToolCallsInput.from_hash(payload)
          input.calls.each do |entry|
            existing = @registry.find_tool_call(entry.idempotency_key)
            @registry.record_tool_call(Registry::ToolCallRecord.from_hash(
                                         entry.to_h.merge("run_id" => input.run_id,
                                                          "created_at" => existing&.created_at || now)
                                       ))
            audit(input.run_id, entry) if Status::FINAL.include?(entry.status) && existing&.status != entry.status
          end
          stream(input.run_id, input.calls.map { |entry| stream_event(entry) })
          { "recorded" => input.calls.size }
        end

        private

        # A call dispatched or held for approval is `tool_call_started`; its final record
        # `tool_result`, with the start of the result the model saw.
        sig { params(entry: Payloads::ToolCallEntry).returns(Registry::NewStreamEvent) }
        def stream_event(entry)
          final = Status::FINAL.include?(entry.status)
          payload = { "tool_call_id" => entry.call.id, "name" => entry.call.name, "arguments" => entry.call.arguments,
                      "turn" => entry.turn, "source" => entry.source, "server" => entry.server,
                      "status" => entry.status, "decision" => entry.decision&.to_h, "approval_id" => entry.approval_id }
          payload.merge!(result_fields(entry)) if final
          Registry::NewStreamEvent.new(kind: final ? Kind::TOOL_RESULT : Kind::TOOL_CALL_STARTED, payload: payload,
                                       dedupe_key: "tool:#{entry.idempotency_key}:#{entry.status}")
        end

        sig { params(entry: Payloads::ToolCallEntry).returns(T::Hash[String, T.untyped]) }
        def result_fields(entry)
          preview = entry.result_preview.to_s
          { "result_status" => entry.result_status, "duration_ms" => entry.duration_ms, "preview" => preview,
            "result_ref" => entry.result_ref,
            "truncated" => !entry.result_ref.nil? || preview.length >= Workflows::Results::PREVIEW_CHARS }
        end

        sig { params(run_id: String, entry: Payloads::ToolCallEntry).void }
        def audit(run_id, entry)
          detail = { "tool_call_id" => entry.call.id, "name" => entry.call.name, "turn" => entry.turn,
                     "source" => entry.source, "server" => entry.server, "result_ref" => entry.result_ref,
                     "arguments" => entry.call.arguments, "status" => entry.status,
                     "result_status" => entry.result_status, "decision" => entry.decision&.to_h,
                     "approval_id" => entry.approval_id, "result_sha256" => entry.result_sha256 }
          @registry.record_audit(Registry::AuditEvent.new(run_id: run_id, kind: "tool_call", actor: "agent",
                                                          detail: detail, created_at: now))
        end
      end

      # cost.record: a ledger row written by the workflow (subagent settlement, sandbox metering).
      class CostRecord < Base
        activity_name Catalog::COST_RECORD

        sig { params(payload: T::Hash[String, T.untyped]).returns(T::Hash[String, T.untyped]) }
        def execute(payload)
          input = Payloads::CostRecordInput.from_hash(payload)
          @registry.record_cost(Registry::CostRecord.from_hash(input.to_h.merge("created_at" => now)))
          {}
        end
      end

      # Every brain activity, instantiated with the shared dependencies. `bundle_root` is
      # where relative bundle URIs live (subagent.prepare; FLEET_BUNDLE_ROOT when nil).
      sig do
        params(registry: Registry::Store, router: ModelRouter, clock: Clock, bundle_root: T.nilable(String))
          .returns(T::Array[Base])
      end
      def self.all(registry:, router:, clock: DEFAULT_CLOCK, bundle_root: nil)
        [
          LlmComplete.new(registry: registry, router: router, clock: clock),
          TranscriptCompact.new(registry: registry, router: router, clock: clock),
          TranscriptInit.new(registry: registry, clock: clock), TranscriptAppend.new(registry: registry, clock: clock),
          TranscriptLoadSkill.new(registry: registry, clock: clock), MemoryGet.new(registry: registry, clock: clock),
          MemorySet.new(registry: registry, clock: clock), RegistryUpdateRun.new(registry: registry, clock: clock),
          FindingsRecord.new(registry: registry, clock: clock),
          RegistryRecordAudit.new(registry: registry, clock: clock),
          RegistryRecordToolCalls.new(registry: registry, clock: clock),
          CostRecord.new(registry: registry, clock: clock),
          SubagentPrepare.new(registry: registry, clock: clock, bundle_root: bundle_root),
          SubagentCollect.new(registry: registry, clock: clock)
        ]
      end
    end
  end
end
