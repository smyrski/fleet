# typed: false
# frozen_string_literal: true

require "stringio"
require "fleet/cli/agent"

RSpec.describe Fleet::CLI::Agent do
  let(:out) { StringIO.new }
  let(:calls) { [] }
  let(:replies) { [] }
  let(:env) { { "FLEET_GATEWAY_URL" => "http://gw:3000/", "FLEET_API_TOKEN" => "tok", "USER" => "alice" } }
  let(:transport) do
    lambda do |method, uri, token, body|
      calls << [method, uri.to_s, token, body && JSON.parse(body)]
      replies.shift || [200, "{}"]
    end
  end
  let(:cli) { described_class.new(out: out, env: env, transport: transport) }

  let(:arm) do
    { "bundle_hash" => "sha256:v1", "finished" => 4, "succeeded" => 3, "failed" => 1, "running" => 1,
      "spend_usd_micros" => 40, "approvals" => 2, "denials" => 1 }
  end
  let(:status_body) do
    { "agent" => "payments/triage", "active_bundle_hash" => "sha256:v1",
      "rollout" => { "rollout" => { "id" => "ro_1", "started_at" => "2026-11-08T00:00:00Z",
                                    "spec" => { "percent" => 20 }, "candidate_bundle_hash" => "sha256:v2" },
                     "stable" => arm, "candidate" => arm.merge("bundle_hash" => "sha256:v2"),
                     "decision" => "hold", "reason" => "1s left" } }
  end

  it "prints the canary and both arms" do
    replies << [200, JSON.generate(status_body)]
    expect(cli.run(%w[status payments/triage])).to eq(0)
    expect(calls).to eq([["GET", "http://gw:3000/api/agents/payments/triage/rollout", "tok", nil]])
    expect(out.string).to eq(<<~TEXT)
      payments/triage: active sha256:v1
      canary ro_1 since 2026-11-08T00:00:00Z: 20% to sha256:v2
        stable    sha256:v1: 3/4 succeeded, 1 failed, 1 running, 40 micro-USD, 1/2 approvals denied
        candidate sha256:v2: 3/4 succeeded, 1 failed, 1 running, 40 micro-USD, 1/2 approvals denied
        next: hold (1s left)
    TEXT
  end

  it "says when there is no canary or no active version, and prints JSON on request" do
    replies << [200, JSON.generate("agent" => "a/b", "active_bundle_hash" => nil, "rollout" => nil)]
    replies << [200, JSON.generate("agent" => "a/b")]
    expect(cli.run(%w[status a/b])).to eq(0)
    expect(out.string).to eq("a/b: active none\nno active canary\n")
    out.truncate(0)
    out.rewind
    expect(cli.run(%w[status a/b --json])).to eq(0)
    expect(JSON.parse(out.string)).to eq("agent" => "a/b")
  end

  it "promotes and rolls back with the actor and reason" do
    reply = { "rollout" => { "status" => "promoted", "id" => "ro_1" }, "active_bundle_hash" => "sha256:v2" }
    replies << [200, JSON.generate(reply)] << [200, JSON.generate(reply)]
    expect(cli.run(%w[promote a/b --reason ok])).to eq(0)
    expect(cli.run(%w[rollback a/b --actor bob --gateway http://other --token t2])).to eq(0)
    expect(calls).to eq([["POST", "http://gw:3000/api/agents/a/b/rollout/promote", "tok",
                          { "actor" => "alice", "reason" => "ok" }],
                         ["POST", "http://other/api/agents/a/b/rollout/rollback", "t2",
                          { "actor" => "bob", "reason" => "" }]])
    expect(out.string.lines.first).to eq("promoted rollout ro_1: active version is now sha256:v2\n")
  end

  it "pins a bundle hash, defaulting the actor to cli without USER" do
    replies << [200, JSON.generate("agent" => "a/b", "active_bundle_hash" => "sha256:v9")]
    cli = described_class.new(out: out, env: env.except("USER"), transport: transport)
    expect(cli.run(%w[pin a/b sha256:v9])).to eq(0)
    expect(calls.last).to eq(["POST", "http://gw:3000/api/agents/a/b/pin", "tok",
                              { "bundle_hash" => "sha256:v9", "actor" => "cli" }])
    expect(out.string).to eq("pinned a/b to sha256:v9\n")
  end

  it "reports refusals, unparseable answers and unreachable gateways as 1" do
    replies << [409, JSON.generate("error" => "no active canary")] << [500, "oops"] << [502, "[1]"]
    expect { expect(cli.run(%w[promote a/b])).to eq(1) }.to output(/409 no active canary/).to_stderr
    expect { expect(cli.run(%w[promote a/b])).to eq(1) }.to output(/500 oops/).to_stderr
    expect { expect(cli.run(%w[promote a/b])).to eq(1) }.to output(/502 \[1\]/).to_stderr
    failing = described_class.new(out: out, env: env, transport: ->(*_args) { raise Errno::ECONNREFUSED })
    expect { expect(failing.run(%w[status a/b])).to eq(1) }.to output(/cannot reach the gateway/).to_stderr
  end

  it "rejects bad usage with 2" do
    expect { expect(cli.run([])).to eq(2) }.to output(/usage: fleet agent/).to_stderr
    expect { expect(cli.run(%w[explode a/b])).to eq(2) }.to output(/usage/).to_stderr
    expect { expect(cli.run(%w[status nope])).to eq(2) }.to output(/usage/).to_stderr
    expect { expect(cli.run(%w[pin a/b])).to eq(2) }.to output(/usage/).to_stderr
    expect { expect(cli.run(%w[status a/b --bogus])).to eq(2) }.to output(/invalid option/).to_stderr
    bare = described_class.new(out: out, env: {}, transport: transport)
    expect { expect(bare.run(%w[status a/b])).to eq(2) }.to output(/FLEET_GATEWAY_URL/).to_stderr
    expect(calls).to eq([])
  end

  it "sends GETs and POSTs with the bearer token over Net::HTTP" do
    http = instance_double(Net::HTTP)
    seen = []
    allow(Net::HTTP).to receive(:start).and_yield(http)
    allow(http).to receive(:request) do |request|
      seen << [request.method, request["Authorization"], request.body]
      instance_double(Net::HTTPResponse, code: "200", body: "{}")
    end
    expect(described_class::HTTP.call("GET", URI("https://gw/x"), "tok", nil)).to eq([200, "{}"])
    expect(described_class::HTTP.call("POST", URI("http://gw/x"), "tok", "{}")).to eq([200, "{}"])
    expect(seen).to eq([["GET", "Bearer tok", nil], ["POST", "Bearer tok", "{}"]])
    expect(Net::HTTP).to have_received(:start).with("gw", 443, use_ssl: true)
    expect(Net::HTTP).to have_received(:start).with("gw", 80, use_ssl: false)
  end

  it "defaults to stdout, the process environment and Net::HTTP" do
    expect(described_class.new).to be_a(described_class)
  end
end
