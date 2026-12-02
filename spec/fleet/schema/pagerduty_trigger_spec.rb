# typed: false
# frozen_string_literal: true

require "fleet/schema/pagerduty_trigger"

RSpec.describe Fleet::Schema::PagerdutyTrigger do
  describe ".parse" do
    it "defaults to triggered incidents of every service and urgency" do
      trigger = described_class.parse({ "type" => "pagerduty" })
      expect(trigger).to have_attributes(event_types: ["incident.triggered"], services: [], urgencies: [])
    end

    it "reads the filters" do
      trigger = described_class.parse({ "event_types" => ["incident.reopened"], "services" => ["PF9KMXH"],
                                        "urgencies" => ["high"] })
      expect(trigger).to have_attributes(event_types: ["incident.reopened"], services: ["PF9KMXH"], urgencies: ["high"])
    end
  end

  describe "#mismatch" do
    let(:trigger) { described_class.new(services: %w[PF9KMXH Checkout], urgencies: ["high"]) }

    define_method(:check) do |event_type: "incident.triggered", id: "PF9KMXH", name: "Payments API", urgency: "high"|
      trigger.mismatch(event_type: event_type, service_id: id, service_name: name, urgency: urgency)
    end

    it "is nil when the event type, the service (by id or name) and the urgency match" do
      expect(check).to be_nil
      expect(check(id: "PX", name: "Checkout")).to be_nil
    end

    it "names the first filter the event fails" do
      expect(check(event_type: "incident.resolved")).to eq("event type incident.resolved is not in event_types")
      expect(check(id: "PX", name: "Search")).to eq("service Search is not in services")
      expect(check(id: "PX", name: nil)).to eq("service PX is not in services")
      expect(check(id: nil, name: nil)).to eq("service unknown is not in services")
      expect(check(urgency: "low")).to eq("urgency low is not in urgencies")
      expect(check(urgency: nil)).to eq("urgency unknown is not in urgencies")
    end

    it "matches every service and urgency when those filters are empty" do
      expect(described_class.new.mismatch(event_type: "incident.triggered", service_id: nil, service_name: nil,
                                          urgency: nil)).to be_nil
    end
  end

  describe ".problems" do
    it "accepts known values and absent filters" do
      expect(described_class.problems({ "type" => "pagerduty" })).to eq([])
      expect(described_class.problems({ "event_types" => %w[incident.triggered incident.reopened],
                                        "services" => ["PF9KMXH"], "urgencies" => %w[high low] })).to eq([])
    end

    it "names empty lists, blanks, repeats and unknown values" do
      expect(described_class.problems({ "event_types" => [], "services" => ["", "A", "A"],
                                        "urgencies" => %w[high urgent] })).to eq(
                                          [["event_types", "event_types must not be empty; leave it out to match " \
                                                           "every value"],
                                           ["urgencies", "urgencies has unknown urgent; expected high, low"],
                                           ["services", "services must not contain empty values"],
                                           ["services", "services lists a value twice"]]
                                        )
      expect(described_class.problems({ "event_types" => ["incident.triggerd"] }).first.last)
        .to start_with("event_types has unknown incident.triggerd; expected incident.acknowledged")
    end
  end
end
