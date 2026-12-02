# typed: false
# frozen_string_literal: true

require "rackup"
require "rackup/handler/webrick"
require "webrick"
require "fleet/testing/fake_slack"

module E2E
  # Serves a fake (Fleet::Testing::FakeSlack::App by default, or the FakeSts::App) on
  # 127.0.0.1 from a thread of the spec process. The gateway and the workers are host
  # processes, so SLACK_API_URL and AWS_ENDPOINT_URL_STS reach it directly; specs read what
  # they sent through its HTTP control endpoints.
  class FakeSlackServer
    START_TIMEOUT_MS = 10_000

    def self.start(port:, log_path:, app: Fleet::Testing::FakeSlack::App.new, name: "the fake Slack", host: "127.0.0.1")
      new(port: port, log_path: log_path, app: app, name: name, host: host).tap(&:start)
    end

    def initialize(port:, log_path:, app:, name:, host: "127.0.0.1")
      @host = host
      @port = port
      @log_path = log_path
      @app = app
      @name = name
      @server = nil
    end

    def start
      ready = Queue.new
      log = WEBrick::Log.new(@log_path, WEBrick::BasicLog::INFO)
      @thread = Thread.new do
        Rackup::Handler::WEBrick.run(@app, Host: @host, Port: @port, AccessLog: [], Logger: log,
                                           StartCallback: -> { ready << true }) do |server|
          @server = server
        end
      end
      E2E.wait_until(timeout_ms: START_TIMEOUT_MS, interval_ms: 50, message: "#{@name} on port #{@port}") do
        !ready.empty? || (@thread.alive? ? false : @thread.value)
      end
    end

    def stop
      @server&.shutdown
      @thread&.join(5)
    end
  end
end
