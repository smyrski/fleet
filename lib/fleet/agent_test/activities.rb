# typed: strict
# frozen_string_literal: true

require "temporalio/activity"
require "temporalio/error"
require "fleet/contracts"
require "fleet/registry"
require "fleet/workflows/activity_catalog"
require "fleet/workflows/payloads"
require "fleet/brain/activities"
require "fleet/brain/model_router"
require "fleet/agent_test/script"

module Fleet
  module AgentTest
    # The activities a `fleet test` run executes. The brain side is the real brain, every
    # activity including llm.complete, on the run's registry store with a router pointed at
    # the fake model (FakeModel). The sandbox and control queues are fixtures: tool results
    # come from the Script, and no sandbox is ever started.
    module Activities
      extend T::Sig

      Catalog = Workflows::ActivityCatalog
      Payloads = Workflows::Payloads
      Payload = T.type_alias { T::Hash[String, T.untyped] }

      # Base for the sandbox and control fixtures: each holds the case's Script.
      class Fixture < Temporalio::Activity::Definition
        extend T::Sig

        sig { params(script: Script).void }
        def initialize(script)
          super()
          @script = script
        end
      end

      class ToolInvoke < Fixture
        activity_name Catalog::TOOL_INVOKE

        sig { params(payload: Payload).returns(Payload) }
        def execute(payload)
          @script.invoke(Contracts::ToolInvokeInput.from_hash(payload)).to_h
        end
      end

      # Fixture results are never offloaded, so there is nothing to page through.
      class ReadMore < Fixture
        activity_name Catalog::TOOL_READ_MORE

        sig { params(_payload: Payload).returns(Payload) }
        def execute(_payload)
          Payloads::TextOutput.new(content: "error: fleet test fixtures have no paged results", found: false).to_h
        end
      end

      # No OpenAPPA runtime runs under `fleet test`, so a turn's end has no one to tell.
      class TurnEnd < Fixture
        activity_name Catalog::TOOL_TURN_END

        sig { params(payload: Payload).returns(Payload) }
        def execute(payload)
          payload
        end
      end

      class SandboxStart < Fixture
        activity_name Catalog::SANDBOX_START

        sig { params(payload: Payload).returns(Payload) }
        def execute(payload)
          input = Contracts::SandboxStartInput.from_hash(payload)
          Contracts::SandboxStartOutput.new(sandbox_id: "fleet-test-#{input.run_id}", task_queue: input.task_queue,
                                            mode: "local").to_h
        end
      end

      class SandboxStop < Fixture
        activity_name Catalog::SANDBOX_STOP

        sig { params(_payload: Payload).returns(Payload) }
        def execute(_payload)
          {}
        end
      end

      # Progress, questions and the final message are not delivered anywhere; the transcript
      # holds what the model posted.
      class Notify < Fixture
        activity_name Catalog::NOTIFY_MESSAGE

        sig { params(_payload: Payload).returns(Payload) }
        def execute(_payload)
          {}
        end
      end

      # The decision itself is signalled by the runner once the workflow is waiting.
      class ApprovalRequest < Fixture
        activity_name Catalog::APPROVAL_REQUEST

        sig { params(_payload: Payload).returns(Payload) }
        def execute(_payload)
          {}
        end
      end

      # The workflow persists each decision it applies; a test run has no approval records.
      class ApprovalRecordDecision < Fixture
        activity_name Catalog::APPROVAL_RECORD_DECISION

        sig { params(_payload: Payload).returns(Payload) }
        def execute(_payload)
          {}
        end
      end

      # Activities per task queue for one case: brain, control, and the run's sandbox queue.
      sig do
        params(registry: Registry::Store, router: Brain::ModelRouter, script: Script)
          .returns(T::Hash[Symbol, T::Array[Temporalio::Activity::Definition]])
      end
      def self.for_case(registry:, router:, script:)
        {
          brain: Brain::Activities.all(registry: registry, router: router),
          control: [SandboxStart.new(script), SandboxStop.new(script), Notify.new(script),
                    ApprovalRequest.new(script), ApprovalRecordDecision.new(script)],
          sandbox: [ToolInvoke.new(script), ReadMore.new(script), TurnEnd.new(script)]
        }
      end
    end
  end
end
