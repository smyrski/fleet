# typed: strict
# frozen_string_literal: true

require "temporalio/api"
require "temporalio/client"
require "temporalio/error"
require "sorbet-runtime"
require "fleet/contracts"

module Fleet
  module Control
    # Asks Temporal whether a run's workflow exists and is still running, and which run owns
    # it. Whoever starts a run's workflow writes the owning run id into its memo
    # (`Gateway::Launcher`, `fleet test`, `fleet run --local`), so a dedupe key reused by a
    # later trigger is told apart from the run that started the execution.
    #
    # A run records the namespace its workflow lives in. The probe asks that namespace on
    # its own connection; a namespace this server does not have (an ephemeral `fleet test`
    # server's, say) is `UNKNOWN`, never `MISSING`: a workflow the probe cannot see is not
    # proof that it is gone.
    class WorkflowProbe
      extend T::Sig

      RUNNING = "running"
      CLOSED = "closed"
      MISSING = "missing"
      UNKNOWN = "unknown"

      Status = Temporalio::Client::WorkflowExecutionStatus
      # How a closed execution ended, by its Temporal status.
      CLOSED_AS = T.let({ Status::COMPLETED => "completed", Status::FAILED => "failed", Status::CANCELED => "canceled",
                          Status::TERMINATED => "terminated", Status::CONTINUED_AS_NEW => "continued_as_new",
                          Status::TIMED_OUT => "timed_out" }.freeze, T::Hash[T.untyped, String])

      class State < T::Struct
        include Contracts::Serializable

        const :status, String # running | closed | missing | unknown
        const :run_id, T.nilable(String), default: nil # the owning run, from the memo
        # How a closed execution ended (completed, failed, canceled, terminated, ...).
        const :closed_as, T.nilable(String), default: nil
      end

      sig { params(client: Temporalio::Client).void }
      def initialize(client:)
        @client = client
        @clients = T.let({ client.namespace => client }, T::Hash[String, Temporalio::Client])
      end

      # The latest execution with this workflow id in `namespace` (the probe's own when
      # nil). Any RPC error other than NOT_FOUND is raised: an unreachable Temporal must
      # never read as "no workflow".
      sig { params(workflow_id: String, namespace: T.nilable(String)).returns(State) }
      def state(workflow_id, namespace: nil)
        client = client_for(namespace || @client.namespace)
        return State.new(status: UNKNOWN) if client.nil?

        describe(client, workflow_id)
      end

      private

      sig { params(client: Temporalio::Client, workflow_id: String).returns(State) }
      def describe(client, workflow_id)
        description = client.workflow_handle(workflow_id).describe
        status = description.status
        running = status == Temporalio::Client::WorkflowExecutionStatus::RUNNING
        owner = description.memo&.fetch("run_id", nil)
        State.new(status: running ? RUNNING : CLOSED, run_id: owner.is_a?(String) ? owner : nil,
                  closed_as: running ? nil : status_name(status))
      rescue Temporalio::Error::RPCError => e
        raise unless e.code == Temporalio::Error::RPCError::Code::NOT_FOUND

        State.new(status: MISSING)
      end

      sig { params(status: T.untyped).returns(String) }
      def status_name(status) = CLOSED_AS.fetch(status, status.to_s)

      # A client for `namespace` on the probe's connection, or nil when the server has no
      # such namespace. Temporal answers NOT_FOUND for a workflow in a namespace it does not
      # know, so the namespace is checked first; one that exists is remembered.
      sig { params(namespace: String).returns(T.nilable(Temporalio::Client)) }
      def client_for(namespace)
        known = @clients[namespace]
        return known if known

        @client.workflow_service.describe_namespace(
          Temporalio::Api::WorkflowService::V1::DescribeNamespaceRequest.new(namespace: namespace)
        )
        @clients[namespace] = Temporalio::Client.new(connection: @client.connection, namespace: namespace,
                                                     data_converter: @client.data_converter)
      rescue Temporalio::Error::RPCError => e
        raise unless e.code == Temporalio::Error::RPCError::Code::NOT_FOUND

        nil
      end
    end
  end
end
