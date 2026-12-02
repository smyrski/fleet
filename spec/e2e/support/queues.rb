# typed: false
# frozen_string_literal: true

require "aws-sdk-sqs"
require "fileutils"
require "json"
require "securerandom"
require "yaml"

module E2E
  # A queue and its dead-letter queue on the stack's ElasticMQ (compose service `sqs`), and
  # an agent whose `queue` trigger reads it, for the queue-trigger specs. Each example gets
  # fresh names, so a kept stack never shares a consumer between examples.
  module Queues
    def suffix = (@suffix ||= SecureRandom.hex(3))
    def queue_name = "e2e-orders-#{suffix}"
    def dlq_name = "#{queue_name}-dlq"

    def sqs
      @sqs ||= Aws::SQS::Client.new(region: "us-east-1", endpoint: sqs_url,
                                    credentials: Aws::Credentials.new("e2e", "e2e"))
    end

    # ElasticMQ as the host reaches it.
    def sqs_url = "http://127.0.0.1:#{stack.ports.fetch('sqs')}"

    def queue_url(name) = "#{sqs_url}/000000000000/#{name}"

    # The queue and its dead-letter queue, with a redrive policy of one receive.
    def create_queues
      E2E.wait_until(timeout_ms: 30_000, message: "ElasticMQ at #{sqs_url}") do
        sqs.create_queue(queue_name: dlq_name)
      rescue Seahorse::Client::NetworkingError
        nil
      end
      arn = sqs.get_queue_attributes(queue_url: queue_url(dlq_name), attribute_names: ["QueueArn"])
               .attributes.fetch("QueueArn")
      policy = JSON.generate("deadLetterTargetArn" => arn, "maxReceiveCount" => 1)
      sqs.create_queue(queue_name: queue_name, attributes: { "RedrivePolicy" => policy })
    end

    # The checked-in agent, copied with a fresh name and `queue` on this example's queue.
    def deploy_queue_agent(template, name)
      create_queues
      dir = File.join(stack.work_dir, "agents", name)
      FileUtils.rm_rf(dir)
      FileUtils.mkdir_p(File.dirname(dir))
      FileUtils.cp_r(File.join(E2E::Helpers::AGENTS, template), dir)
      path = File.join(dir, "agent.yaml")
      yaml = YAML.safe_load_file(path)
      yaml["metadata"]["name"] = name
      yaml["spec"]["triggers"][0]["queue"] = queue_url(queue_name)
      File.write(path, YAML.dump(yaml))
      deploy_agent(dir)
      name
    end

    def send_message(body, tenant: nil)
      attributes = tenant ? { "tenant" => { data_type: "String", string_value: tenant } } : {}
      sqs.send_message(queue_url: queue_url(queue_name), message_body: body, message_attributes: attributes)
    end

    # The trigger event of `agent`'s queue consumer with `dedupe_key` (any, when nil) that
    # satisfies the block, once the gateway has recorded it.
    def wait_for_event(agent, dedupe_key, &condition)
      E2E.wait_until(timeout_ms: 60_000, message: "a queue trigger event for #{agent} (#{dedupe_key})") do
        trigger_events.find do |e|
          e.event.agent.name == agent && e.event.source == "queue" &&
            (dedupe_key.nil? || e.event.dedupe_key == dedupe_key) && condition.call(e)
        end
      end
    end

    # [visible, in flight] messages on the queue.
    def queue_counts(name)
      attributes = sqs.get_queue_attributes(
        queue_url: queue_url(name),
        attribute_names: %w[ApproximateNumberOfMessages ApproximateNumberOfMessagesNotVisible]
      ).attributes
      [Integer(attributes.fetch("ApproximateNumberOfMessages")),
       Integer(attributes.fetch("ApproximateNumberOfMessagesNotVisible"))]
    end

    # Every message was deleted: nothing visible and nothing in flight.
    def wait_for_queue_empty(name)
      E2E.wait_until(timeout_ms: 30_000, message: "#{name} to be empty") { queue_counts(name) == [0, 0] }
    end
  end
end
