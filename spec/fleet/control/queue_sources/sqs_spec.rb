# typed: false
# frozen_string_literal: true

require "fleet/control/queue_sources/sqs"

RSpec.describe Fleet::Control::QueueSources::Sqs do
  let(:queue) { "https://sqs.eu-west-1.amazonaws.com/123456789012/orders" }
  let(:client) { Aws::SQS::Client.new(stub_responses: true, region: "eu-west-1") }
  let(:sqs) { described_class.new(client: client, queue_url: queue) }
  let(:static) do
    Fleet::AwsCredentials.resolve({ "AWS_ACCESS_KEY_ID" => "AKIA", "AWS_SECRET_ACCESS_KEY" => "s",
                                    "AWS_SESSION_TOKEN" => "t" }, session_name: "test")
  end

  define_method(:message) do |id|
    Fleet::Control::ReceivedMessage.new(id: id, receipt: "r-#{id}", body: "{}")
  end

  describe ".build" do
    define_method(:built_region) do |url, env = {}|
      trigger = Fleet::Schema::QueueTrigger.new(queue: url)
      described_class.build(trigger, credentials: static, env: env).instance_variable_get(:@client).config.region
    end

    it "signs for the queue's region, else AWS_REGION, else us-east-1" do
      local = "http://127.0.0.1:9324/000000000000/q"
      expect([built_region(queue, "AWS_REGION" => "us-west-2"), built_region(local, "AWS_REGION" => "ap-south-1"),
              built_region(local)]).to eq(%w[eu-west-1 ap-south-1 us-east-1])
    end

    it "signs with Fleet's credential chain" do
      trigger = Fleet::Schema::QueueTrigger.new(queue: queue)
      provider = described_class.build(trigger, credentials: static, env: {})
                                .instance_variable_get(:@client).config.credentials
      expect([provider.set?, provider.credentials.access_key_id, provider.credentials.session_token])
        .to eq([true, "AKIA", "t"])
    end

    it "refuses to build without AWS credentials" do
      expect { described_class.build(Fleet::Schema::QueueTrigger.new(queue: queue), credentials: nil, env: {}) }
        .to raise_error(described_class::Error, /queue triggers need AWS credentials/)
    end
  end

  it "long-polls with every attribute and maps the messages, keeping string attributes only" do
    client.stub_responses(:receive_message, messages: [
                            { message_id: "m-1", receipt_handle: "rh-1", body: '{"a":1}',
                              attributes: { "ApproximateReceiveCount" => "2" },
                              message_attributes: { "tenant" => { data_type: "String", string_value: "acme" },
                                                    "blob" => { data_type: "Binary", binary_value: "\x00" } } }
                          ])
    messages = sqs.receive(max: 4, wait_seconds: 10, visibility_seconds: 60)
    expect(messages.map(&:serialize)).to eq([{ "id" => "m-1", "receipt" => "rh-1", "body" => '{"a":1}',
                                               "attributes" => { "ApproximateReceiveCount" => "2" },
                                               "message_attributes" => { "tenant" => "acme" } }])
    request = client.api_requests.last
    expect(request[:params]).to eq(queue_url: queue, max_number_of_messages: 4, wait_time_seconds: 10,
                                   visibility_timeout: 60, message_system_attribute_names: ["All"],
                                   message_attribute_names: ["All"])
  end

  it "deletes by receipt handle" do
    sqs.delete(message("a"))
    expect(client.api_requests.last.values_at(:operation_name, :params))
      .to eq([:delete_message, { queue_url: queue, receipt_handle: "r-a" }])
  end

  it "changes visibility in one batch and returns the messages it still holds" do
    client.stub_responses(:change_message_visibility_batch,
                          successful: [{ id: "0" }],
                          failed: [{ id: "1", sender_fault: true, code: "ReceiptHandleIsInvalid" }])
    expect(sqs.change_visibility([message("a"), message("b")], 0).map(&:id)).to eq(["a"])
    expect(client.api_requests.last[:params][:entries]).to eq(
      [{ id: "0", receipt_handle: "r-a", visibility_timeout: 0 },
       { id: "1", receipt_handle: "r-b", visibility_timeout: 0 }]
    )
    expect(sqs.change_visibility([], 30)).to eq([])
  end
end
