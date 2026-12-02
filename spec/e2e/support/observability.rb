# typed: false
# frozen_string_literal: true

require "fleet/testing/fake_otlp"
require "fleet/testing/fake_siem"
require_relative "fake_slack_server"

module E2E
  # Tracing and SIEM export for the stack (design §16, §17, docs/e2e.md), mixed into Stack:
  # every process exports spans to a fake OTLP/HTTP receiver, and the control worker streams
  # the audit trail to a fake SIEM collector. Both are Rack apps served from threads of the
  # spec process, like the fake Slack. They start with the first process environment (no
  # process can run before it) and stop when the spec process exits.
  module Observability
    SIEM_TOKEN = "e2e-siem-token"

    def fake_otlp_port = (@fake_otlp_port ||= Integer(@env["FLEET_E2E_FAKE_OTLP_PORT"] || E2E.free_port))
    def fake_siem_port = (@fake_siem_port ||= Integer(@env["FLEET_E2E_FAKE_SIEM_PORT"] || E2E.free_port))
    def fake_otlp_url = "http://127.0.0.1:#{fake_otlp_port}"
    def fake_siem_url = "http://127.0.0.1:#{fake_siem_port}"

    # Short batching so spans reach the receiver within a second, and a short SIEM pass
    # interval and gap grace so specs see records quickly.
    def observability_env
      start_observability
      { "OTEL_EXPORTER_OTLP_ENDPOINT" => fake_otlp_url, "OTEL_BSP_SCHEDULE_DELAY" => "200",
        "FLEET_SIEM_URL" => "#{fake_siem_url}/ingest", "FLEET_SIEM_TOKEN" => SIEM_TOKEN,
        "FLEET_SIEM_INTERVAL_MS" => "200", "FLEET_SIEM_GAP_GRACE_MS" => "1000" }
    end

    private

    def start_observability
      return if @observability

      FileUtils.mkdir_p(log_dir)
      @observability = [
        FakeSlackServer.start(port: fake_otlp_port, log_path: File.join(log_dir, "fake-otlp.log"),
                              app: Fleet::Testing::FakeOtlp::App.new, name: "the fake OTLP receiver"),
        FakeSlackServer.start(port: fake_siem_port, log_path: File.join(log_dir, "fake-siem.log"),
                              app: Fleet::Testing::FakeSiem::App.new, name: "the fake SIEM")
      ]
      servers = @observability
      at_exit { servers.each(&:stop) }
    end
  end

  # Mixed in here rather than in stack.rb, which is at its class-length budget.
  class Stack
    include Observability
  end

  # Reads the spans every process exported (lib/fleet/testing/fake_otlp.rb).
  class FakeOtlpClient
    def initialize(base_url)
      @http = HttpClient.new(base_url)
    end

    # Every span received, oldest first; `trace_id` narrows to one trace.
    def spans(trace_id: nil)
      @http.get(trace_id ? "/_fake/spans?trace_id=#{trace_id}" : "/_fake/spans").body.fetch("spans")
    end

    # Waits until the block, given the spans, answers truthy; returns its answer.
    def wait_for(message, trace_id: nil, timeout_ms: 60_000)
      E2E.wait_until(timeout_ms: timeout_ms, interval_ms: 500, message: message) { yield(spans(trace_id: trace_id)) }
    end
  end

  # Reads and steers the fake SIEM collector (lib/fleet/testing/fake_siem.rb).
  class FakeSiemClient
    def initialize(base_url)
      @http = HttpClient.new(base_url)
    end

    def events = @http.get("/_fake/events").body.fetch("events")
    def refused = @http.get("/_fake/events").body.fetch("refused")
    def down! = @http.put("/_fake/mode", { "status" => 503 })
    def up! = @http.put("/_fake/mode", { "status" => 200 })
  end
end
