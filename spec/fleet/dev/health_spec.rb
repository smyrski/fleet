# typed: false
# frozen_string_literal: true

require "socket"
require "pg"
require "temporalio/client"
require "fleet/dev/health"

RSpec.describe Fleet::Dev::Health do
  let(:now) { [0] }
  let(:sleeps) { [] }
  let(:health) do
    described_class.new(timeout_ms: 1000, interval_ms: 400, clock: -> { now[0] },
                        sleeper: lambda { |ms|
                          sleeps << ms
                          now[0] += ms
                        })
  end

  it "returns as soon as the probe is true" do
    answers = [false, false, true]
    health.wait("postgres") { answers.shift }
    expect(sleeps).to eq([400, 400])
  end

  it "treats a probe that raises as not ready yet" do
    answers = [-> { raise "refused" }, -> { raise LoadError, "no pg" }, -> { true }]
    health.wait("postgres") { answers.shift.call }
    expect(sleeps).to eq([400, 400])
  end

  it "ends the wait at once when the probe raises a Fleet::Dev::Error" do
    expect { health.wait("brain") { raise Fleet::Dev::Error, "brain exited during startup" } }
      .to raise_error(Fleet::Dev::Error, "brain exited during startup")
    expect(sleeps).to eq([])
  end

  it "raises after the timeout" do
    expect { health.wait("temporal") { false } }
      .to raise_error(Fleet::Dev::Error, "timed out after 1000ms waiting for temporal")
    expect(sleeps).to eq([400, 400, 400])
  end

  it "uses the monotonic clock and a real sleep by default" do
    expect(described_class::MONOTONIC.call).to be_a(Integer)
    expect { described_class::SLEEP.call(1) }.not_to raise_error
    expect { described_class.new.wait("now") { true } }.not_to raise_error
  end

  it "probes a TCP port" do
    server = TCPServer.new("127.0.0.1", 0)
    probe = described_class.tcp(server.addr[1])
    expect(probe.call).to be(true)
    server.close
    expect(probe.call).to be(false)
  end

  it "probes an HTTP endpoint, with Basic auth when given a password" do
    stub_request(:get, "http://127.0.0.1:53000/healthz").to_return(status: 200)
    stub_request(:get, "http://127.0.0.1:53000/ui").with(basic_auth: %w[dev pw]).to_return(status: 204)
    stub_request(:get, "http://127.0.0.1:53000/down").to_return(status: 503)
    expect(described_class.http("http://127.0.0.1:53000/healthz").call).to be(true)
    expect(described_class.http("http://127.0.0.1:53000/ui", password: "pw").call).to be(true)
    expect(described_class.http("http://127.0.0.1:53000/down").call).to be(false)
  end

  it "probes Postgres with a query, closing the connection even when it fails" do
    connection = instance_double(PG::Connection, exec: nil, close: nil)
    allow(PG).to receive(:connect).with("postgres://db").and_return(connection)
    expect(described_class.postgres("postgres://db").call).to be(true)
    allow(connection).to receive(:exec).and_raise(PG::Error, "starting up")
    expect { described_class.postgres("postgres://db").call }.to raise_error(PG::Error)
    expect(connection).to have_received(:close).twice
  end

  it "probes Temporal by connecting a client" do
    allow(Temporalio::Client).to receive(:connect).with("127.0.0.1:57233", "default")
    expect(described_class.temporal("127.0.0.1:57233").call).to be(true)
    expect(Temporalio::Client).to have_received(:connect)
  end
end
