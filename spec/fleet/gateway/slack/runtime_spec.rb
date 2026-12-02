# typed: false
# frozen_string_literal: true

require "rails_helper"

RSpec.describe Fleet::Gateway::Slack::Runtime do
  # The handlers reach the gateway's launcher, which must not dial a real Temporal.
  before do
    described_class.reset!
    Fleet::Gateway::Runtime.reset!
    allow(Temporalio::Client).to receive(:connect).and_return(instance_double(Temporalio::Client))
  end

  after do
    described_class.reset!
    Fleet::Gateway::Runtime.reset!
  end

  it "builds the client from configuration, aimed at the configured API root" do
    described_class.config = Fleet::Gateway::Slack::Config.new(signing_secret: "s", bot_token: "xoxb-1",
                                                               api_url: "http://stub/api")
    client = described_class.client
    expect(client.inspect).to include("base_url=http://stub/api")
    approvers = described_class.approvers
    router = described_class.router
    expect([described_class.client, described_class.approvers,
            described_class.router]).to eq([client, approvers, router])
    expect([described_class.events, described_class.interactions, described_class.commands].map(&:class))
      .to eq([Fleet::Gateway::Slack::Events, Fleet::Gateway::Slack::Interactions, Fleet::Gateway::Slack::Commands])
  end

  it "reads the environment and refuses to build a client without a bot token" do
    expect(described_class.config).to be_a(Fleet::Gateway::Slack::Config)
    described_class.config = Fleet::Gateway::Slack::Config.new
    expect { described_class.client }.to raise_error(Fleet::Gateway::HttpError, "Slack is not configured")
  end
end
