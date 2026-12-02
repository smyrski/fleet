# typed: false
# frozen_string_literal: true

require "fleet/gateway/slack/config"

RSpec.describe Fleet::Gateway::Slack::Config do
  it "reads and trims the environment and is configured only with both secrets" do
    config = described_class.from_env("SLACK_SIGNING_SECRET" => " s ", "SLACK_BOT_TOKEN" => "xoxb-1",
                                      "SLACK_APP_ID" => "", "SLACK_API_URL" => "http://stub/api")
    expect([config.signing_secret, config.bot_token, config.app_id, config.api_url]).to eq(["s", "xoxb-1", nil,
                                                                                            "http://stub/api"])
    expect(config.configured?).to be(true)
    expect(described_class.from_env("SLACK_BOT_TOKEN" => "xoxb-1").configured?).to be(false)
    expect(described_class.from_env("SLACK_SIGNING_SECRET" => "s").configured?).to be(false)
    expect(described_class.from_env({}).api_url).to eq("https://slack.com/api")
  end

  it "redacts both secrets" do
    shown = described_class.new(signing_secret: "s3cret", app_id: "A1").inspect
    expect(shown).to eq("#<Fleet::Gateway::Slack::Config app_id=\"A1\" api_url=https://slack.com/api " \
                        "signing_secret=[REDACTED] bot_token=nil>")
  end
end
