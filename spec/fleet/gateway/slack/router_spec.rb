# typed: false
# frozen_string_literal: true

require "fleet/gateway/slack/router"
require "support/factories"

RSpec.describe Fleet::Gateway::Slack::Router do
  subject(:router) { described_class.new(store: store, client: client) }

  let(:store) { Fleet::Registry::MemoryStore.new }
  let(:client) { instance_double(Fleet::Control::Slack::Client, channel_name: nil) }

  define_method(:register) do |name, triggers|
    store.register_agent_version(Fleet::Registry::AgentVersionRecord.new(
                                   team: "payments", name: name, bundle_hash: "sha256:#{name}", bundle_uri: "b.tar",
                                   plan: Factories.run_plan(agent: Factories.agent_ref(name: name)),
                                   triggers: triggers, created_at: "2026-10-31T00:00:00Z"
                                 ))
  end

  it "parses the trigger word after any leading mentions" do
    expect(described_class.parse("<@UBOT> <@U2|ann>  Triage  the api\nnow")).to eq(["triage", "the api\nnow"])
    expect(described_class.parse("triage")).to eq(["triage", ""])
    expect(described_class.parse("<@UBOT>  ")).to be_nil
  end

  it "routes by trigger word, matching channel ids directly and names through Slack once" do
    register("by-id", [{ "type" => "slack", "mention" => "triage", "channels" => ["C1"] }])
    register("anywhere", [{ "type" => "slack", "mention" => "notes", "channels" => "not-a-list" },
                          { "type" => "api" }])
    expect(router.mention("<@UBOT> triage x", "C1").version.name).to eq("by-id")
    expect(router.mention("<@UBOT> notes y", "C7").text).to eq("y")
    expect { router.mention("<@UBOT> triage x", "C2") }.to raise_error(described_class::Rejection, /not enabled/)
    expect { router.mention("<@UBOT> triage x", "C2") }.to raise_error(described_class::Rejection)
    expect(client).to have_received(:channel_name).with("C2").once
  end

  it "says when no agent has a Slack trigger word" do
    register("silent", [{ "type" => "slack" }])
    expect { router.mention("go now", "C1") }
      .to raise_error(described_class::Rejection, "Unknown trigger word `go`. Available: none.")
  end
end
