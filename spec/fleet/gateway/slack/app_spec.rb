# typed: false
# frozen_string_literal: true

require "rails_helper"

RSpec.describe Fleet::Gateway::Slack::App do
  subject(:app) do
    described_class.new(store: store, ingress: instance_double(Fleet::Gateway::Ingress),
                        launcher: instance_double(Fleet::Gateway::Launcher), client: client,
                        access: instance_double(Fleet::Gateway::Slack::Access),
                        router: instance_double(Fleet::Gateway::Slack::Router),
                        authority: instance_double(Fleet::Gateway::Authority), logger: Logger.new(log))
  end

  let(:store) { Fleet::Registry::MemoryStore.new }
  let(:client) { instance_double(Fleet::Control::Slack::Client) }
  let(:log) { StringIO.new }

  it "logs and carries on when Slack refuses an ephemeral note or a post" do
    allow(client).to receive(:post_ephemeral).and_raise(Fleet::Control::Slack::Client::Error, "chat.postEphemeral: x")
    allow(client).to receive(:post_message).and_raise(Fleet::Control::Slack::Client::Error, "chat.postMessage: y")
    app.ephemeral("C1", "U1", "hi")
    expect(app.post("C1", "hi")).to be_nil
    expect(log.string).to include("slack ephemeral failed channel=C1 error=chat.postEphemeral: x")
      .and include("slack post failed channel=C1 error=chat.postMessage: y")
    expect(app.now).to match(/\A\d{4}-\d\d-\d\dT/)
  end
end
