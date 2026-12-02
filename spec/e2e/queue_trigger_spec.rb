# typed: false
# frozen_string_literal: true

require_relative "support/queues"

# A `queue` trigger end to end (design §7.5): the control worker's consumer long-polls a
# real SQS-compatible queue (ElasticMQ in compose), signing with the IRSA credentials the
# fake STS issues, and hands each message to the real gateway, which maps it through the
# active version's trigger and admits it like any other event. The spec sends messages
# with the SQS API and checks what the gateway wrote to Postgres and what is left on the
# queue and its dead-letter queue.
RSpec.describe "Queue trigger end to end", :e2e do
  include E2E::Queues

  before { fake_llm.load("queue_messages") }

  it "starts a run per message, absorbs a duplicate, and drops an invalid message, deleting all three" do
    agent = deploy_queue_agent("e2e-queue", "e2e-queue-#{suffix}")
    send_message('{"order_id":"o-1","amount":5}', tenant: "acme")

    accepted = wait_for_event(agent, "queue:0:o-1") { |e| e.accepted && e.reason.to_s.empty? }
    expect(accepted.event.payload).to include("message" => { "order_id" => "o-1", "amount" => 5 },
                                              "queue" => queue_url(queue_name),
                                              "message_attributes" => { "tenant" => "acme" })
    expect(accepted.event.caller.to_h).to eq("type" => "service", "id" => "fleet-queue:e2e/#{agent}:0")
    run = wait_for_run(accepted.run_id)
    expect(run.status).to eq("succeeded")
    expect(transcript(run.run_id)[1].content).to include("Trigger source: queue", '"order_id": "o-1"')
    wait_for_queue_empty(queue_name)

    # The same order again (a producer retry: a new SQS message id): no second run.
    send_message('{"order_id":"o-1","amount":5}')
    duplicate = wait_for_event(agent, "queue:0:o-1") { |e| e.reason == "duplicate_event" }
    expect(duplicate.run_id).to eq(run.run_id)
    expect(audit_events(run.run_id).map(&:kind)).to include("trigger_accepted", "trigger_duplicate_event")

    # Not JSON: recorded as rejected with the body, never a run, and deleted.
    send_message("order o-2, please")
    invalid = wait_for_event(agent, nil) { |e| e.event.dedupe_key.start_with?("queue:0:invalid:") }
    expect([invalid.accepted, invalid.reason, invalid.event.payload["body"]])
      .to eq([false, "invalid_message: message body is not valid JSON", "order o-2, please"])

    wait_for_queue_empty(queue_name)
    expect(queue_counts(dlq_name)).to eq([0, 0])
    expect(Registry::Run.where(team: "e2e", name: agent).count).to eq(1)
    # The consumer signed with the control worker's own IRSA identity.
    expect(fake_sts.calls.pluck("role_session_name")).to include(start_with("fleet-control-"))
  end

  it "leaves a message refused for quota on the queue until its redrive policy dead-letters it" do
    agent = deploy_queue_agent("e2e-queue-quota", "e2e-queue-quota-#{suffix}")
    send_message('{"order_id":"o-9"}')

    refused = wait_for_event(agent, "queue:0:o-9") { |e| !e.accepted }
    expect(refused.reason).to eq("quota_exceeded: daily quota $0.500000 exceeded: $0.000000 used, " \
                                 "$1.000000 requested")
    expect(Registry::Run.where(team: "e2e", name: agent).count).to eq(0)
    expect(queue_counts(queue_name)).to eq([0, 1]) # kept, in flight until its visibility timeout ends

    # maxReceiveCount 1: the next receive after the visibility timeout moves it to the DLQ.
    E2E.wait_until(timeout_ms: 60_000, message: "the refused message in #{dlq_name}") do
      queue_counts(dlq_name) == [1, 0]
    end
    expect(queue_counts(queue_name)).to eq([0, 0])
    dead = sqs.receive_message(queue_url: queue_url(dlq_name), wait_time_seconds: 1).messages
    expect(dead.map(&:body)).to eq(['{"order_id":"o-9"}'])
  end
end
