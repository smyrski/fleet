# typed: false
# frozen_string_literal: true

require "stringio"
require "fleet/cli"

RSpec.describe Fleet::CLI::Chargeback do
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

  let(:report) do
    { "status" => "closed", "period" => "2026-10", "from" => "2026-10-01T00:00:00Z", "to" => "2026-11-01T00:00:00Z",
      "total_usd_micros" => 1_500_007, "adjustments_usd_micros" => 7, "unmapped_usd_micros" => 7,
      "ledger_usd_micros" => 1_500_007, "reconciled" => true,
      "statements" => [{ "team" => "payments", "total_usd_micros" => 1_500_000, "calls" => 3,
                         "unmapped_usd_micros" => 0 },
                       { "team" => "search", "total_usd_micros" => 7, "calls" => 1, "unmapped_usd_micros" => 7 }] }
  end

  it "prints a month's statements per team" do
    replies << [200, JSON.generate(report)]
    expect(cli.run(%w[statement 2026-10 --team payments,search])).to eq(0)
    expect(calls).to eq([["GET", "http://gw:3000/api/chargeback/statements?period=2026-10&team=payments%2Csearch",
                          "tok", nil]])
    expect(out.string).to eq(<<~TEXT)
      2026-10 (closed): $1.500007 charged, $0.000007 adjustments, $0.000007 unmapped, reconciles with the ledger (1500007 micro-USD)
        payments                        $1.500000  3 rows, $0.000000 unmapped
        search                          $0.000007  1 rows, $0.000007 unmapped
    TEXT
  end

  it "prints a range as CSV or JSON as the gateway sent it" do
    replies << [200, "period,from\r\n"]
    expect(cli.run(%w[range 2026-10-01 2026-10-15 --csv])).to eq(0)
    expect(calls.last[1]).to eq("http://gw:3000/api/chargeback/statements?from=2026-10-01&to=2026-10-15&format=csv")
    expect(out.string).to eq("period,from\r\n")
    out.truncate(0)
    out.rewind
    replies << [200, JSON.generate(report.merge("period" => nil, "status" => "range", "reconciled" => false))]
    expect(cli.run(%w[range 2026-10-01 2026-10-15 --json])).to eq(0)
    expect(JSON.parse(out.string)["status"]).to eq("range")
    out.truncate(0)
    out.rewind
    replies << [200, JSON.generate(report.merge("period" => nil, "status" => "range", "reconciled" => false))]
    cli.run(%w[range 2026-10-01 2026-10-15])
    expect(out.string.lines.first).to start_with("2026-10-01T00:00:00Z to 2026-11-01T00:00:00Z (range):")
    expect(out.string.lines.first).to include("DOES NOT reconcile")
  end

  it "closes a month as the user, and says when it already was" do
    replies << [201, JSON.generate(report)] << [200, JSON.generate(report)]
    expect(cli.run(%w[close 2026-10])).to eq(0)
    expect(calls.last).to eq(["POST", "http://gw:3000/api/chargeback/periods/2026-10/close", "tok",
                              { "actor" => "alice" }])
    expect(cli.run(%w[close 2026-10 --actor bob])).to eq(0)
    expect(calls.last.last).to eq("actor" => "bob")
    expect(out.string.lines.grep(/2026-10 \(closed\)/).map { |l| l.split(" (").first })
      .to eq(["closed 2026-10", "already closed 2026-10"])
  end

  it "lists closed months" do
    replies << [200, JSON.generate("periods" => [])]
    replies << [200, JSON.generate("periods" => [{ "period" => "2026-10", "closed_at" => "2026-11-02T00:00:00Z",
                                                   "closed_by" => "api:alice", "statements" => 2,
                                                   "total_usd_micros" => 5 }])]
    expect(cli.run(["periods"])).to eq(0)
    expect(cli.run(["periods"])).to eq(0)
    expect(calls.map { |c| c[1] }).to all(eq("http://gw:3000/api/chargeback/periods"))
    expect(out.string).to eq("no month has been closed\n" \
                             "2026-10  closed 2026-11-02T00:00:00Z by api:alice: 2 teams, $0.000005\n")
  end

  it "reports refusals and unreachable gateways with exit 1" do
    replies << [409, JSON.generate("error" => "2026-11 has not ended")] << [502, "<html>"] << [500, "[1]"]
    expect { expect(cli.run(%w[close 2026-11])).to eq(1) }.to output(/close: 409 2026-11 has not ended/).to_stderr
    expect { expect(cli.run(%w[periods])).to eq(1) }.to output(/periods: 502 <html>/).to_stderr
    expect { expect(cli.run(%w[periods])).to eq(1) }.to output(/periods: 500 \[1\]/).to_stderr
    failing = described_class.new(out: out, env: env, transport: ->(*_args) { raise Errno::ECONNREFUSED })
    expect { expect(failing.run(%w[periods])).to eq(1) }.to output(/cannot reach the gateway/).to_stderr
  end

  it "prints usage for bad arguments or a missing gateway" do
    expect { expect(cli.run(%w[statement])).to eq(2) }.to output(/usage: fleet chargeback/).to_stderr
    expect { expect(cli.run(%w[nope])).to eq(2) }.to output(/usage/).to_stderr
    expect { expect(cli.run(%w[periods --bogus])).to eq(2) }.to output(/invalid option: --bogus/).to_stderr
    bare = described_class.new(out: out, env: {}, transport: transport)
    expect { expect(bare.run(%w[periods])).to eq(2) }.to output(/set --gateway/).to_stderr
    flagged = described_class.new(out: out, env: {}, transport: transport)
    replies << [200, JSON.generate("periods" => [])] << [201, JSON.generate(report)]
    expect(flagged.run(%w[periods --gateway http://g --token t])).to eq(0)
    expect(calls.last[1]).to eq("http://g/api/chargeback/periods")
    nouser = described_class.new(out: out, env: env.except("USER"), transport: transport)
    nouser.run(%w[close 2026-10])
    expect(calls.last.last).to eq("actor" => "cli")
  end

  it "is a fleet command" do
    expect(Fleet::CLI::COMMANDS.fetch("chargeback")).to be(described_class)
  end
end
