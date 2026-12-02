# typed: false
# frozen_string_literal: true

require "fleet/gateway/slack/access"
require "support/factories"

RSpec.describe Fleet::Gateway::Slack::Access do
  subject(:access) { described_class.new(store: store, approvers: approvers) }

  let(:store) { Fleet::Registry::MemoryStore.new }
  let(:approvers) { Fleet::Gateway::Slack::Approvers.new(client: instance_double(Fleet::Control::Slack::Client)) }
  let(:run) { Factories.run_record }

  it "names user-id approvers as mentions and handles literally" do
    plan = Factories.run_plan(approvals: Fleet::Contracts::ApprovalSpec.new(approvers: ["U0LEAD", "@oncall"]))
    store.register_agent_version(Fleet::Registry::AgentVersionRecord.new(
                                   team: "payments", name: "k8s-alert-triage", bundle_hash: "sha256:abc",
                                   bundle_uri: "b.tar", plan: plan, created_at: "x"
                                 ))
    expect(access.allowed_description(run)).to eq("<@U0LEAD>, @oncall")
    expect(access.may_control?("U0LEAD", run)).to be(true)
  end
end
