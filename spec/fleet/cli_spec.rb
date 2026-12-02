# typed: false
# frozen_string_literal: true

require "fleet/cli"
require "support/agent_fixture"

RSpec.describe Fleet::CLI do
  before do
    allow(Fleet::Controller::ScriptIntrospector).to receive(:new).and_return(AgentFixture::FakeIntrospector.new)
  end

  it "dispatches validate and bundle" do
    expect { expect(described_class.run(["validate", AgentFixture::EXAMPLE_DIR])).to eq(0) }
      .to output(%r{OK   payments/k8s-alert-triage}).to_stdout
    expect { expect(described_class.run(["bundle"])).to eq(2) }.to output(/usage: fleet bundle/).to_stderr
    expect(described_class::COMMANDS.keys).to eq(%w[doctor run validate bundle test record eval agent chargeback])
  end
end
