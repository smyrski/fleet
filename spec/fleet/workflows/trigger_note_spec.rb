# typed: false
# frozen_string_literal: true

require "fleet/workflows/trigger_note"

RSpec.describe Fleet::Workflows::TriggerNote do
  it "passes an update it does not recognise through as JSON" do
    expect(described_class.message({ "status" => "resolved" })).to eq("Trigger update:\n{\"status\":\"resolved\"}")
    expect(described_class.message({ "alert" => { "status" => "firing" }, "event" => "x" }))
      .to start_with("Trigger update:\n")
    expect(described_class.message({ "event" => { "event_type" => "service.updated" } })).to start_with("Trigger")
    expect(described_class.message({ "event" => { "event_type" => 1 } })).to start_with("Trigger update:")
  end

  it "calls out a resolved alert" do
    expect(described_class.message({ "alert" => { "status" => "resolved" } }))
      .to eq("The triggering alert has resolved. Finish once nothing is left to report.\n" \
             "Trigger update:\n{\"alert\":{\"status\":\"resolved\"}}")
  end

  it "calls out a resolved PagerDuty incident" do
    expect(described_class.message({ "event" => { "event_type" => "incident.resolved" } }))
      .to start_with("The triggering PagerDuty incident has resolved. Finish once nothing is left to report.\n" \
                     "Trigger update:\n{\"event\"")
  end

  it "names any other PagerDuty incident event and who did it" do
    acked = { "event" => { "event_type" => "incident.acknowledged", "agent" => { "id" => "P1", "name" => "Dana" } } }
    expect(described_class.message(acked))
      .to start_with("PagerDuty update on the triggering incident: incident.acknowledged by Dana.\nTrigger update:")
    expect(described_class.message({ "event" => { "event_type" => "incident.escalated", "agent" => "x" } }))
      .to start_with("PagerDuty update on the triggering incident: incident.escalated.\n")
  end
end
