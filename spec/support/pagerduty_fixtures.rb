# typed: false
# frozen_string_literal: true

require "json"

# PagerDuty Webhooks v3 deliveries, written from the published v3 payload shape
# (spec/e2e/fixtures/pagerduty); unit, request and e2e specs share them.
module PagerdutyFixtures
  DIR = File.expand_path("../e2e/fixtures/pagerduty", __dir__)

  # The parsed delivery `name` (incident_triggered, incident_acknowledged, ...), with
  # `event` fields and `data` fields merged over the fixture's.
  def self.load(name, event: {}, data: {})
    body = JSON.parse(File.read(File.join(DIR, "#{name}.json")))
    body["event"].merge!(event)
    body["event"]["data"].merge!(data)
    body
  end
end
