# typed: false
# frozen_string_literal: true

require "rails_helper"
require "support/factories"

# Shared setup for gateway request specs: configured secrets, a Temporal client double
# behind a real Launcher, a quiet logger, and helpers for JSON requests.
RSpec.shared_context "with the gateway runtime" do
  let(:secrets) do
    { "api" => "api-secret", "alertmanager" => "am-secret", "grafana" => "gf-secret", "generic" => "hook-secret",
      "database" => "db-secret", "queue" => "q-secret" }
  end
  let(:client) { instance_double(Temporalio::Client, namespace: "default") }
  let(:handle) { instance_double(Temporalio::Client::WorkflowHandle) }
  let(:store) { Fleet::Gateway::Runtime.store }
  let(:started) { {} } # run id of the most recent start_workflow call

  before do
    Fleet::Gateway::Runtime.reset!
    Fleet::Gateway::Runtime.config = Fleet::Gateway::Config.new(webhook_secrets: secrets, max_parallel: 2,
                                                                rate_limit_per_minute: 100)
    Fleet::Gateway::Runtime.launcher = Fleet::Gateway::Launcher.new(client: client, bundle_root: "/bundles")
    Fleet::Gateway::Runtime.logger = Logger.new(nil)
  end

  after { Fleet::Gateway::Runtime.reset! }

  define_method(:json) { JSON.parse(response.body) }

  define_method(:post_json) do |path, body, headers = {}|
    post path, params: body, headers: { "CONTENT_TYPE" => "application/json" }.merge(headers)
  end

  define_method(:bearer) { |secret| { "Authorization" => "Bearer #{secret}" } }

  define_method(:signed) { |body, secret| { "X-Fleet-Signature" => Fleet::Gateway::Auth.sign(body, secret) } }

  define_method(:register_agent) do |team: "payments", name: "k8s-alert-triage", triggers: []|
    store.register_agent_version(
      Fleet::Registry::AgentVersionRecord.new(team: team, name: name, bundle_hash: "sha256:abc",
                                              bundle_uri: "#{team}/#{name}.tar", plan: Factories.run_plan,
                                              triggers: triggers, created_at: "2026-10-31T00:00:00Z")
    )
  end

  # The workflow "starts" and its memo names the run that owns it: the new run unless
  # `owner` is given, which simulates USE_EXISTING attaching to an older execution.
  define_method(:stub_start) do |owner: nil|
    allow(client).to receive(:start_workflow) do |_workflow, input, **_options|
      started[:run_id] = input["run_id"]
      handle
    end
    allow(handle).to receive(:describe) do
      memo = { "run_id" => owner || started[:run_id] }
      instance_double(Temporalio::Client::WorkflowExecution::Description, memo: memo)
    end
  end

  define_method(:stub_signal) do |delivered: true|
    allow(client).to receive(:workflow_handle).and_return(handle)
    if delivered
      allow(handle).to receive(:signal)
    else
      error = Temporalio::Error::RPCError.new("not found", code: Temporalio::Error::RPCError::Code::NOT_FOUND,
                                                           raw_grpc_status: nil)
      allow(handle).to receive(:signal).and_raise(error)
    end
  end
end
