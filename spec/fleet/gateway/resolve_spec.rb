# typed: false
# frozen_string_literal: true

require "fleet/gateway/resolve"

RSpec.describe Fleet::Gateway::Resolve do
  describe ".signal?" do
    it "signals by default, including when the source has no declared trigger" do
      expect(described_class.signal?([], "alertmanager")).to be(true)
      expect(described_class.signal?([{ "type" => "grafana", "on_resolve" => "ignore" }], "alertmanager")).to be(true)
      expect(described_class.signal?([{ "type" => "alertmanager" }], "alertmanager")).to be(true)
    end

    it "drops resolves only when every trigger for the source ignores them" do
      ignore = { "type" => "grafana", "on_resolve" => "ignore" }
      signal = { "type" => "grafana", "on_resolve" => "signal" }
      expect(described_class.signal?([ignore], "grafana")).to be(false)
      expect(described_class.signal?([ignore, signal], "grafana")).to be(true)
    end
  end

  it "explains each outcome" do
    expect(described_class.reason(wanted: false, delivered: false, workflow_id: "wf")).to eq("on_resolve is ignore")
    expect(described_class.reason(wanted: true, delivered: true, workflow_id: "wf")).to eq("signaled trigger_update")
    expect(described_class.reason(wanted: true, delivered: false, workflow_id: "wf"))
      .to eq("no running workflow for wf")
  end
end
