# typed: false
# frozen_string_literal: true

require "logger"
require "net/http"
require "stringio"
require "fleet/sandbox/appa/relay"

# The consult below is what the v0.38.1 runtime posted to a loopback authority binding
# when driven by hand (ADR-0008 appendix): no Authorization header of its own.
RSpec.describe Fleet::Sandbox::Appa::Relay do
  let(:log) { StringIO.new }
  let(:gateway) { "http://gateway.test/appa/authority" }
  let(:relay) { described_class.new(target: gateway, token: "run_1.sig", logger: Logger.new(log)) }
  let(:consult) do
    JSON.generate({ version: 1, kind: "authority", name: "fleet-approval",
                    declaration: { hint: "Ask.", permits: { attention: ["*"], audience_missing: "public",
                                                            effects_containing: [], trust_below: "trusted" } },
                    artifact: { arguments: { v: "2" }, requirements: [{ kind: "trust", required: "trusted" }],
                                tool: "mcp/probe/deploy" } })
  end

  define_method(:request) do |method: "POST", path: "/appa/authority", body: consult|
    relay.call("REQUEST_METHOD" => method, "PATH_INFO" => path, "rack.input" => StringIO.new(body))
  end

  it "forwards the consult unchanged with the run's token and returns the gateway's answer unchanged" do
    answer = '{"version":1,"answer":{"ruling":"approve","reason":"approved by oncall"}}'
    stub_request(:post, gateway)
      .with(body: consult, headers: { "Authorization" => "Bearer run_1.sig", "Content-Type" => "application/json" })
      .to_return(status: 200, body: answer,
                 headers: { "Content-Type" => "application/json", "X-Fleet-Approval-Request" => "run_1:appa:x",
                            "Set-Cookie" => "dropped" })
    expect(request).to eq([200, { "content-type" => "application/json", "x-fleet-approval-request" => "run_1:appa:x" },
                           [answer]])
    expect(log.string).to include("appa authority consult -> gateway HTTP 200")
  end

  it "passes the gateway's refusals through, so the runtime treats them as no answer" do
    stub_request(:post, gateway).to_return(status: 404, body: '{"error":"unknown run"}')
    expect(request).to eq([404, {}, ['{"error":"unknown run"}']])
  end

  it "answers 502 when the gateway cannot be reached and 503 when it has nowhere to go" do
    stub_request(:post, gateway).to_raise(Errno::ECONNREFUSED)
    status, _, body = request
    expect([status, JSON.parse(body.first)]).to eq([502, { "error" => "gateway unreachable: Errno::ECONNREFUSED" }])
    expect(log.string).to include("gateway unreachable")

    unconfigured = described_class.new(target: nil, token: "t", logger: Logger.new(log))
    status, = unconfigured.call("REQUEST_METHOD" => "POST", "PATH_INFO" => "/appa/authority",
                                "rack.input" => StringIO.new("{}"))
    expect(status).to eq(503)
    tokenless = described_class.new(target: gateway, token: nil, logger: Logger.new(log))
    expect(tokenless.call("REQUEST_METHOD" => "POST", "PATH_INFO" => "/appa/authority",
                          "rack.input" => StringIO.new("{}")).first).to eq(503)
  end

  it "serves only the authority path, health, and bodies up to its cap" do
    expect(request(method: "GET", path: "/health")).to eq([200, { "content-type" => "text/plain" }, ["ok"]])
    expect(request(path: "/hook").first).to eq(404)
    expect(request(method: "GET").first).to eq(405)
    expect(request(body: "x" * (described_class::MAX_BODY_BYTES + 1)).first).to eq(413)
  end

  it "uses TLS towards an https gateway" do
    secure = described_class.new(target: "https://gateway.test/appa/authority", token: "t", logger: Logger.new(log))
    stub_request(:post, "https://gateway.test/appa/authority").to_return(status: 200, body: "{}")
    expect(secure.call("REQUEST_METHOD" => "POST", "PATH_INFO" => "/appa/authority",
                       "rack.input" => StringIO.new("{}")).first).to eq(200)
  end

  it "listens on loopback and stops" do
    WebMock.disable_net_connect!(allow_localhost: true)
    live = described_class.new(target: nil, token: nil, port: 0, logger: Logger.new(log))
    expect(live.start).to equal(live.start)
    expect(live.port).to be_positive
    expect(live.url).to eq("http://127.0.0.1:#{live.port}/appa/authority")
    expect(live.host).to eq("127.0.0.1")
    expect(Net::HTTP.get_response(URI("http://127.0.0.1:#{live.port}/health")).body).to eq("ok")
    expect(log.string).to include("appa authority relay listening on #{live.url}")
  ensure
    live&.stop
    live&.stop
    WebMock.disable_net_connect!
  end

  it "reports the configured port before it starts" do
    expect(relay.port).to eq(18_788)
  end

  it "notes the approval the gateway answered pending, and nothing for a ruling" do
    stub_request(:post, gateway).to_return(
      { status: 409, body: "{}", headers: { "X-Fleet-Approval-Request" => "run_1:appa:x" } },
      { status: 409, body: "{}" },
      { status: 200, body: "{}", headers: { "X-Fleet-Approval-Request" => "run_1:appa:y" } }
    )
    expect(request.first).to eq(409)
    expect(relay.pending).to eq("run_1:appa:x")
    request
    request
    expect(relay.pending).to eq("run_1:appa:x") # neither a header-less 409 nor a 200 is pending
  end

  describe "#hold" do
    let(:ticks) { { ms: 0 } }
    let(:slept) { [] }

    around do |example|
      WebMock.disable_net_connect!(allow_localhost: true)
      example.run
    ensure
      WebMock.disable_net_connect!
    end

    define_method(:held_relay) do |port|
      described_class.new(target: gateway, token: "run_1.sig", port: port, logger: Logger.new(log),
                          clock_ms: -> { ticks[:ms] }, sleep_ms: lambda { |ms|
                            slept << ms
                            ticks[:ms] += ms
                          })
    end

    it "listens only while the block runs, starting with no pending approval" do
      live = held_relay(0)
      stub_request(:post, gateway).to_return(status: 409, body: "{}",
                                             headers: { "X-Fleet-Approval-Request" => "run_1:appa:x" })
      result = live.hold(wait_ms: 1000) do
        expect(live.pending).to be_nil
        Net::HTTP.post(URI(live.url), consult, "Content-Type" => "application/json").code
      end
      expect([result, live.pending, live.port]).to eq(["409", "run_1:appa:x", 0])
      expect(live.hold(wait_ms: 1000) { live.pending }).to be_nil
    end

    it "waits for a port another sandbox holds, then gives up with Busy" do
      taken = TCPServer.new("127.0.0.1", 0)
      port = taken.addr[1]
      live = held_relay(port)
      expect { live.hold(wait_ms: 250) { :never } }
        .to raise_error(described_class::Busy, /127\.0\.0\.1:#{port} stayed busy for 250ms/)
      expect(slept).to eq([100, 100, 100])

      slept.clear
      ticks[:ms] = 0
      allow(live).to receive(:start).and_wrap_original do |original|
        taken.close unless taken.closed? || slept.empty?
        original.call
      end
      expect(live.hold(wait_ms: 1000) { :ran }).to eq(:ran)
      expect(slept).to eq([100])
    ensure
      taken&.close unless taken&.closed?
    end

    it "uses a real clock and sleep by default" do
      live = described_class.new(target: gateway, token: "t", port: 0, logger: Logger.new(log))
      expect(live.hold(wait_ms: 10) { :ok }).to eq(:ok)
    end
  end
end
