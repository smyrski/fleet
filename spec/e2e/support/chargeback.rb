# typed: false
# frozen_string_literal: true

require "fileutils"
require "fleet/testing/fake_finance"
require_relative "fake_slack_server"

module E2E
  # The chargeback push for the stack (design §13 "Chargeback", docs/e2e.md), mixed into
  # Stack: the control worker posts closed statements to a fake finance intake, a Rack app
  # served from a thread of the spec process like the fake SIEM, polling every 200 ms.
  module ChargebackStack
    FINANCE_TOKEN = "e2e-finance-token"

    def fake_finance_port = (@fake_finance_port ||= Integer(@env["FLEET_E2E_FAKE_FINANCE_PORT"] || E2E.free_port))
    def fake_finance_url = "http://127.0.0.1:#{fake_finance_port}"

    # The in-process fakes' settings: observability (OTLP, SIEM) and the finance intake.
    def fakes_env = observability_env.merge(chargeback_env)

    def chargeback_env
      start_fake_finance
      { "FLEET_CHARGEBACK_URL" => "#{fake_finance_url}/statements", "FLEET_CHARGEBACK_TOKEN" => FINANCE_TOKEN,
        "FLEET_CHARGEBACK_NAME" => "e2e-finance", "FLEET_CHARGEBACK_INTERVAL_MS" => "200" }
    end

    private

    def start_fake_finance
      return if @fake_finance

      FileUtils.mkdir_p(log_dir)
      @fake_finance = FakeSlackServer.start(port: fake_finance_port, log_path: File.join(log_dir, "fake-finance.log"),
                                            app: Fleet::Testing::FakeFinance::App.new, name: "the fake finance intake")
      server = @fake_finance
      at_exit { server.stop }
    end
  end

  class Stack
    include ChargebackStack
  end

  # Reads and steers the fake finance intake (lib/fleet/testing/fake_finance.rb).
  class FakeFinanceClient
    def initialize(base_url)
      @http = HttpClient.new(base_url)
    end

    def state = @http.get("/_fake/statements").body
    def booked = state.fetch("booked")
    def deliveries = state.fetch("deliveries")
    def lose_replies!(count) = @http.put("/_fake/mode", { "lose_replies" => count })
    def down! = @http.put("/_fake/mode", { "status" => 503 })
    def up! = @http.put("/_fake/mode", { "status" => 200 })
  end
end
