# typed: strict
# frozen_string_literal: true

require "json"
require "sorbet-runtime"
require "fleet/contracts"
require "fleet/registry"
require "fleet/workflows/builtins"
require "fleet/agent_test/expectations"

module Fleet
  module AgentTest
    # `fleet record` (design §15): turns a finished run in the registry into a `fleet test`
    # case. The model's turns become the case's fake-LLM script, each with the usage the
    # run was billed for; tool results become fixtures matched on the exact arguments the
    # model sent; approval decisions and `ask_human` replies are answered in order; the
    # expectations pin the recorded status and the tools that ran; `baseline` keeps what
    # the run did, for `fleet eval` to compare a replay against.
    #
    # Builtins never reach the sandbox, so they get no fixture; policy denials are
    # reproduced by the candidate's own policy, so they get none either.
    class Recorder
      extend T::Sig

      class Error < StandardError; end

      Doc = T.type_alias { T::Hash[String, T.untyped] }

      BUILTINS = T.let(Workflows::Builtins::NAMES, T::Array[String])
      ASK_HUMAN = "ask_human"
      STATUS_PREFIXES = T.let({ "error: " => Contracts::ToolStatus::ERROR,
                                "timeout: " => Contracts::ToolStatus::TIMEOUT }.freeze, T::Hash[String, String])
      SKIPPED_PREFIXES = ["denied:", "UNKNOWN_OUTCOME:"].freeze

      sig { params(store: Registry::Store).void }
      def initialize(store)
        @store = store
      end

      sig { params(run_id: String, rubric: T::Array[String]).returns(Doc) }
      def record(run_id, rubric: [])
        run = @store.get_run(run_id) or raise Error, "unknown run #{run_id}"
        outcome = run.outcome or raise Error, "run #{run_id} has not finished (status #{run.status})"
        assistants = assistant_messages(run_id)
        results = tool_results(run_id)
        calls = assistants.flat_map(&:tool_calls)
        doc = { "description" => "Recorded from run #{run_id} of #{run.agent} (#{run.bundle_hash})",
                "trigger" => trigger(run), "model" => responses(run_id, assistants),
                "tools" => fixtures(calls, results), "approvals" => approvals(run_id),
                "humans" => humans(calls, results), "expect" => expectation(outcome, calls, results),
                "baseline" => baseline(run, outcome) }
        doc["rubric"] = rubric unless rubric.empty?
        # Plain data with no shared objects, so YAML.dump writes no aliases (the case loader
        # refuses them).
        JSON.parse(JSON.generate(doc.reject { |_, v| v.respond_to?(:empty?) && v.empty? }))
      end

      private

      # Assistant rows across epochs; compaction copies kept rows into the next epoch, so
      # a row repeating an earlier one (same text and tool call ids) is dropped.
      sig { params(run_id: String).returns(T::Array[Registry::MessageRecord]) }
      def assistant_messages(run_id)
        @store.messages(run_id).select { |m| m.role == "assistant" }
              .uniq { |m| [m.content, m.tool_calls.map(&:id)] }
      end

      # Tool results by call id, with offloaded results read back in full.
      sig { params(run_id: String).returns(T::Hash[String, String]) }
      def tool_results(run_id)
        @store.messages(run_id).select { |m| m.role == "tool" }.to_h do |m|
          ref = m.content_ref
          [m.tool_call_id.to_s, (ref && @store.get_blob(ref)) || m.content]
        end
      end

      sig { params(run: Registry::RunRecord).returns(Doc) }
      def trigger(run)
        event = @store.releases.trigger_event(run.trigger_id)&.event
        return { "source" => "api" } if event.nil?

        { "source" => event.source, "payload" => event.payload, "labels" => event.labels }
          .reject { |_, v| v.respond_to?(:empty?) && v.empty? }
      end

      # One scripted response per model turn; turn N's billed usage is the N-th response's.
      sig { params(run_id: String, assistants: T::Array[Registry::MessageRecord]).returns(T::Array[Doc]) }
      def responses(run_id, assistants)
        usage = usage_by_turn(run_id)
        assistants.each_with_index.map do |message, i|
          response = T.let({}, Doc)
          response["text"] = message.content unless message.content.empty?
          unless message.tool_calls.empty?
            response["tool_calls"] = message.tool_calls.map do |c|
              { "name" => c.name, "arguments" => c.arguments, "id" => c.id }
            end
          end
          turn = usage[i + 1]
          response["usage"] = turn if turn
          response
        end
      end

      # Fake-LLM usage keys per turn, summed over the turn's cost rows (fallbacks included).
      # Compaction rows (turn <= 0) are not model turns of the agent loop.
      sig { params(run_id: String).returns(T::Hash[Integer, T::Hash[String, Integer]]) }
      def usage_by_turn(run_id)
        turns = @store.releases.costs_for_run(run_id).select { |c| c.turn.positive? }
        turns.group_by(&:turn).transform_values do |rows|
          { "input_tokens" => rows.sum { |c| c.usage.input_tokens },
            "output_tokens" => rows.sum { |c| c.usage.output_tokens },
            "cache_read_tokens" => rows.sum { |c| c.usage.cached_tokens },
            "cache_creation_tokens" => rows.sum { |c| c.usage.cache_creation_tokens } }
        end
      end

      sig { params(calls: T::Array[Contracts::ToolCall], results: T::Hash[String, String]).returns(T::Array[Doc]) }
      def fixtures(calls, results)
        calls.reject { |c| BUILTINS.include?(c.name) }.filter_map do |call|
          content = results[call.id]
          next nil if content.nil? || SKIPPED_PREFIXES.any? { |p| content.start_with?(p) }

          prefix, status = STATUS_PREFIXES.find { |p, _| content.start_with?(p) }
          fixture = { "tool" => call.name, "arguments" => call.arguments,
                      "result" => prefix ? content.delete_prefix(prefix) : content }
          fixture["status"] = status if status
          fixture
        end
      end

      sig { params(run_id: String).returns(T::Array[Doc]) }
      def approvals(run_id)
        @store.approvals_for_run(run_id).filter_map(&:decision).map do |d|
          { "approved" => d.approved, "approver" => d.approver, "note" => d.note }.compact
        end
      end

      # `ask_human` results read "<from>: <text>" (the dispatcher's format).
      sig { params(calls: T::Array[Contracts::ToolCall], results: T::Hash[String, String]).returns(T::Array[Doc]) }
      def humans(calls, results)
        calls.select { |c| c.name == ASK_HUMAN }.filter_map { |c| results[c.id] }.map do |reply|
          from, text = reply.split(": ", 2)
          text.nil? ? { "text" => reply } : { "from" => from, "text" => text }
        end
      end

      sig do
        params(outcome: Contracts::RunOutcome, calls: T::Array[Contracts::ToolCall],
               results: T::Hash[String, String]).returns(Doc)
      end
      def expectation(outcome, calls, results)
        ran = calls.reject { |c| BUILTINS.include?(c.name) }.select do |c|
          content = results[c.id]
          content && Expectations.status_of(c.name, content) == Expectations::OK
        end
        { "status" => outcome.status, "tools_called" => ran.map(&:name).uniq }
      end

      sig { params(run: Registry::RunRecord, outcome: Contracts::RunOutcome).returns(Doc) }
      def baseline(run, outcome)
        { "run_id" => run.run_id, "bundle_hash" => run.bundle_hash, "status" => outcome.status,
          "turns" => run.turns, "tool_calls" => run.tool_calls, "cost_micros" => run.spend_usd_micros,
          "summary" => outcome.summary }
      end
    end
  end
end
