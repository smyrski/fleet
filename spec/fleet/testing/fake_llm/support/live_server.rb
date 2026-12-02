# typed: false
# frozen_string_literal: true

require "webrick"
require "rackup"
require "rackup/handler/webrick"
require "fleet/testing/fake_llm"

# A FakeLLM::App on a real WEBrick server on an ephemeral 127.0.0.1 port, mounted the way
# bin/fleet-fake-llm serves it. WebMock is switched off around each example: its Net::HTTP
# adapter reads a real response whole before yielding any of it, which hides streaming.
module FakeLLMLiveServer
  def self.included(base)
    base.class_eval do
      let(:hold_timeout_ms) { 5_000 }
      let(:fake_app) { Fleet::Testing::FakeLLM::App.new(hold_timeout_ms: hold_timeout_ms) }
      let(:server) do
        WEBrick::HTTPServer.new(BindAddress: "127.0.0.1", Port: 0, Logger: WEBrick::Log.new(IO::NULL),
                                AccessLog: []).tap { |s| s.mount("/", Rackup::Handler::WEBrick, fake_app) }
      end
      let(:base_url) { "http://127.0.0.1:#{server.config[:Port]}" }

      around do |example|
        WebMock.disable!
        thread = Thread.new { server.start }
        example.run
      ensure
        server.shutdown
        thread&.join(5)
        WebMock.enable!
      end
    end
  end

  def load_script(raw)
    fake_app.load(Fleet::Testing::FakeLLM::Script.parse(raw))
  end
end
