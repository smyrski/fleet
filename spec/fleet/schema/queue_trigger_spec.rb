# typed: false
# frozen_string_literal: true

require "fleet/schema/queue_trigger"

RSpec.describe Fleet::Schema::QueueTrigger do
  let(:queue) { "https://sqs.eu-west-1.amazonaws.com/123456789012/orders.fifo" }

  define_method(:problems) { |config| described_class.problems({ "queue" => queue }.merge(config)) }

  it "parses with defaults: sqs, json, ten per receive, a 60s visibility timeout" do
    expect(described_class.parse("type" => "queue", "queue" => queue).serialize).to eq(
      "provider" => "sqs", "queue" => queue, "format" => "json", "batch_size" => 10, "visibility_timeout_seconds" => 60
    )
    trigger = described_class.parse("queue" => queue, "format" => "text", "batch_size" => 2,
                                    "visibility_timeout" => "5m", "dedupe_key" => "{{ message_id }}")
    expect([trigger.format, trigger.batch_size, trigger.visibility_timeout_seconds, trigger.dedupe_key])
      .to eq(["text", 2, 300, "{{ message_id }}"])
  end

  it "reads the signing region from an SQS host, VPC endpoints included" do
    regions = [queue, "https://vpce-1-a.sqs.us-west-2.vpce.amazonaws.com/123456789012/q",
               "http://127.0.0.1:9324/000000000000/q"].map { |q| described_class.new(queue: q).region }
    expect(regions).to eq(["eu-west-1", "us-west-2", nil])
  end

  it "accepts AWS queues over https and local ones over http on loopback" do
    ["http://localhost:9324/000000000000/q", "http://[::1]:9324/000000000000/q", queue].each do |q|
      expect(described_class.queue_errors(q)).to eq([])
    end
  end

  it "refuses other hosts, credentials, malformed paths, queries and bad URLs" do
    expect(described_class.queue_errors("https://user:pw@sqs.us-east-1.amazonaws.com/12/q?x=1#f")).to eq(
      ["queue must not carry credentials; they come from the platform's AWS identity",
       "queue must be <endpoint>/<12-digit account id>/<queue name>",
       "queue must not have a query or fragment"]
    )
    expect(described_class.queue_errors("http://sqs.us-east-1.amazonaws.com/123456789012/q").first)
      .to start_with("queue must be an https URL on an amazonaws.com host")
    expect(described_class.queue_errors("https://10.0.0.1/123456789012/q").size).to eq(1)
    expect(described_class.queue_errors("https://sqs x/1")).to eq(["queue is not a valid URL"])
  end

  it "checks batch size, visibility timeout and the dedupe template" do
    expect(problems("batch_size" => 10, "visibility_timeout" => 30, "dedupe_key" => "o-{{ message.order.id }}"))
      .to eq([])
    expect(problems("batch_size" => 11, "visibility_timeout" => "13h")).to eq(
      [["batch_size", "batch_size must be at most 10 (an SQS receive limit)"],
       ["visibility_timeout", "visibility_timeout must be between 20s and 12h"]]
    )
    expect(problems("visibility_timeout" => "soon")).to eq(
      [["visibility_timeout", 'invalid duration "soon" (expected e.g. 30s, 10m, 2h, 90d)']]
    )
    expect(problems("visibility_timeout" => 1.5, "batch_size" => "x")).to eq([])
    expect(problems("dedupe_key" => "{{ row.id }}-{{ message_attributes.tenant }}", "format" => "text")).to eq(
      [["dedupe_key", "dedupe_key placeholder {{ row.id }} is not message_id, message.<field> or " \
                      "message_attributes.<name>"]]
    )
    expect(problems("dedupe_key" => "{{ message.id }}", "format" => "text"))
      .to eq([["dedupe_key", "dedupe_key placeholder {{ message.id }} needs format: json"]])
  end

  describe "#parse_body and #dedupe_value" do
    let(:trigger) { described_class.new(queue: queue, dedupe_key: "{{ message.order.id }}/{{ message_attributes.t }}") }
    let(:fields) { { message_id: "m-1", attributes: {}, message_attributes: { "t" => "acme" } } }

    it "parses a JSON object body, or keeps a text body as it is" do
      expect(trigger.parse_body('{"a":1}')).to eq("a" => 1)
      expect(described_class.new(queue: queue, format: "text").parse_body("[1]")).to eq("[1]")
      expect { trigger.parse_body("[1]") }.to raise_error(described_class::InvalidMessage, /not a JSON object/)
      expect { trigger.parse_body("{") }.to raise_error(described_class::InvalidMessage, /not valid JSON/)
    end

    it "fills the template from the body and the message attributes" do
      expect(trigger.dedupe_value(message: { "order" => { "id" => 42 } }, **fields)).to eq("42/acme")
      id_only = described_class.new(queue: queue, dedupe_key: "{{ message_id }}")
      expect(id_only.dedupe_value(message: nil, **fields)).to eq("m-1")
    end

    it "refuses a template value the message does not carry, or that is not a string or integer" do
      [{ "order" => {} }, { "order" => "flat" }, { "order" => { "id" => "" } }, { "order" => { "id" => [1] } }]
        .each do |message|
          expect { trigger.dedupe_value(message: message, **fields) }
            .to raise_error(described_class::InvalidMessage,
                            "dedupe_key references message.order.id, which the message does not carry")
        end
    end

    it "falls back to the FIFO deduplication id, then the message id" do
      plain = described_class.new(queue: queue)
      expect(plain.dedupe_value(message: {}, **fields)).to eq("m-1")
      expect(plain.dedupe_value(message: {}, **fields, attributes: { "MessageDeduplicationId" => "d-9" }))
        .to eq("d-9")
    end
  end
end
