# typed: false
# frozen_string_literal: true

require "net/http"
require "socket"
require "fleet/worker_health"

# Raw HTTP against the health server under test.
module WorkerHealthSpecHelpers
  def get(path) = Net::HTTP.get_response(URI("http://127.0.0.1:#{health.port}#{path}"))

  # Writes `request` on a raw connection (optionally closing the write side) and returns
  # whatever the server sends back before it closes.
  def raw(request, close_write: false)
    socket = TCPSocket.new("127.0.0.1", health.port)
    socket.write(request)
    socket.close_write if close_write
    socket.read
  ensure
    socket&.close
  end
end

RSpec.describe Fleet::WorkerHealth do
  let(:log) { StringIO.new }
  let(:logger) { Logger.new(log) }
  let(:health) { described_class.new(worker: "fleet-brain", port: 0, bind: "127.0.0.1", read_timeout: 0.05).start }

  before { WebMock.disable_net_connect!(allow_localhost: true) }

  after do
    health.stop
    WebMock.disable_net_connect!
  end

  include WorkerHealthSpecHelpers

  describe ".start" do
    it "is off without FLEET_HEALTH_PORT" do
      expect(described_class.start(env: {}, worker: "fleet-brain", logger: logger)).to be_nil
      expect(described_class.start(env: { "FLEET_HEALTH_PORT" => " " }, worker: "fleet-brain", logger: logger))
        .to be_nil
    end

    it "listens on every interface by default and logs where" do
      server = described_class.start(env: { "FLEET_HEALTH_PORT" => "0" }, worker: "fleet-control", logger: logger)
      expect(Net::HTTP.get_response(URI("http://127.0.0.1:#{server.port}/healthz")).code).to eq("200")
      expect(log.string).to include("fleet-control health check on http://0.0.0.0:#{server.port}/healthz")
    ensure
      server&.stop
    end

    it "binds FLEET_HEALTH_BIND when set" do
      server = described_class.start(env: { "FLEET_HEALTH_PORT" => "0", "FLEET_HEALTH_BIND" => "127.0.0.1" },
                                     worker: "fleet-brain", logger: logger)
      expect(log.string).to include("http://127.0.0.1:#{server.port}/healthz")
    ensure
      server&.stop
    end

    it "refuses a port that is not a number" do
      expect { described_class.start(env: { "FLEET_HEALTH_PORT" => "http" }, worker: "w", logger: logger) }
        .to raise_error(ArgumentError)
    end
  end

  it "answers GET /healthz with 200 and the worker's name" do
    response = get("/healthz")
    expect(response.code).to eq("200")
    expect(response["Content-Type"]).to eq("application/json")
    expect(JSON.parse(response.body)).to eq("status" => "ok", "worker" => "fleet-brain")
  end

  it "answers anything else with 404" do
    expect(get("/").code).to eq("404")
    post = raw("POST /healthz HTTP/1.1\r\nHost: x\r\nContent-Length: 0\r\n\r\n")
    expect(post).to start_with("HTTP/1.1 404 Not Found")
  end

  it "drops a connection that sends nothing in time and keeps serving" do
    expect(raw("")).to start_with("HTTP/1.1 404 Not Found")
    expect(get("/healthz").code).to eq("200")
  end

  it "answers a request whose head ends without a blank line" do
    expect(raw("GET /healthz HTTP/1.1\r\nHost: x\r\n", close_write: true)).to start_with("HTTP/1.1 200 OK")
  end

  it "stops reading an endless head after a bounded number of lines" do
    head = "GET /healthz HTTP/1.1\r\n#{"X-Pad: 1\r\n" * (described_class::MAX_HEADER_LINES - 1)}"
    expect(raw(head, close_write: true)).to start_with("HTTP/1.1 200 OK")
  end

  it "survives a probe that hangs up before the answer" do
    socket = TCPSocket.new("127.0.0.1", health.port)
    socket.setsockopt(Socket::SOL_SOCKET, Socket::SO_LINGER, [1, 0].pack("ii"))
    socket.write("GET /healthz HTTP/1.1\r\n\r\n")
    socket.close
    expect(get("/healthz").code).to eq("200")
  end

  it "stops listening when stopped, and stopping twice or before start is harmless" do
    port = health.port
    health.stop
    health.stop
    expect { TCPSocket.new("127.0.0.1", port) }.to raise_error(Errno::ECONNREFUSED)
    expect { described_class.new(worker: "w", port: 0).stop }.not_to raise_error
  end
end
