# typed: false
# frozen_string_literal: true

# Quota reservations through the real gateway and workers (design §13): each run reserves
# its `max_usd_micros` in Postgres before it starts, a full quota answers 503 `quota_exceeded`,
# and the workflow's terminal update settles the reservation to the run's real spend so
# the next trigger fits again. The second example fills the platform daily cap and checks
# that only critical triggers still start.
RSpec.describe "Quotas and the ledger end to end", :e2e do
  let(:agent) { Fleet::Contracts::AgentRef.new(team: "e2e", name: "e2e-quota") }

  before do
    deploy_agent("e2e-quota")
    fake_llm.load("quotas")
  end

  define_method(:entry) { |run_id| Registry::QuotaEntry.find_by(run_id: run_id) }

  define_method(:start) do |dedupe_key|
    gateway.start_run("e2e", "e2e-quota", { "text" => dedupe_key }, dedupe_key: dedupe_key)
  end

  # The reservation was replaced by the run's spend from the cost ledger: the exact integer
  # sum of its cost rows, with nothing lost to rounding on the way.
  define_method(:expect_settled) do |run_id|
    run = wait_for_run(run_id)
    expect(run.status).to eq("succeeded")
    spend = costs(run_id).sum { |c| c.fetch("cost_usd_micros") }
    expect(spend).to be_an(Integer).and be_between(1, 500_000)
    expect(entry(run_id).attributes).to include("settled" => true, "team" => "e2e", "name" => "e2e-quota")
    # the settled reservation, the run row, and SUM(bigint) over the ledger in Postgres
    expect([entry(run_id).amount_usd_micros, run.spend_usd_micros, store.spend_for_run(run_id)]).to eq([spend] * 3)
  end

  it "stores every money column as a bigint of micro-USD" do
    columns = { "costs" => "cost_usd_micros", "runs" => "spend_usd_micros", "quota_entries" => "amount_usd_micros" }
    expect(columns.map { |table, column| column_type(table, column) }).to eq(%w[bigint bigint bigint])
    expect([%w[costs cost_usd], %w[runs spend_usd], %w[quota_entries amount_usd]].map { |t, c| column_type(t, c) })
      .to eq([nil, nil, nil])
    doubles = Registry::Cost.with_connection do |connection|
      connection.select_values("SELECT table_name || '.' || column_name FROM information_schema.columns " \
                               "WHERE table_schema = 'public' AND data_type IN ('double precision', 'real', 'numeric')")
    end
    expect(doubles).to eq([])
  end

  it "reserves max_usd per run, refuses a run over the daily quota, and admits again once runs settle" do
    key = "quota-#{SecureRandom.hex(6)}"
    first = start("#{key}-1")
    second = start("#{key}-2")
    expect([first.status, second.status]).to eq([202, 202])
    run_ids = [first, second].map { |r| r.body.fetch("run_id") }

    # Both runs are mid-turn (held at the fake LLM), so both hold a full reservation.
    fake_llm.wait_for_requests(2)
    run_ids.each do |run_id|
      expect(entry(run_id).attributes).to include("amount_usd_micros" => 1_000_000, "settled" => false)
    end

    refused = start("#{key}-3")
    expect(refused.status).to eq(503)
    expect(refused.body).to include("error" => "quota_exceeded")
    expect(refused.body["reason"])
      .to match(/\Adaily quota \$2\.500000 exceeded: \$2\.\d{6} used, \$1\.000000 requested\z/)
    expect(refused.body["usage"]).to include("reserved_usd_micros" => be >= 2_000_000)
    rejected = trigger_events(dedupe_key: "#{key}-3")
    expect(rejected.map(&:accepted)).to eq([false])
    expect(rejected.first.reason).to start_with("quota_exceeded: daily quota $2.500000 exceeded")
    expect(Registry::Run.where(trigger_id: refused.body.fetch("trigger_id")).count).to eq(0)
    expect(fake_llm.requests.size).to eq(2) # the refused run never reached the model

    fake_llm.open_gate("quota-open")
    [first, second].each { |r| expect(wait_for_workflow(r.body.fetch("workflow_id"))["status"]).to eq("succeeded") }
    run_ids.each { |run_id| expect_settled(run_id) }

    again = start("#{key}-4")
    expect(again.status).to eq(202)
    expect(wait_for_workflow(again.body.fetch("workflow_id"))["status"]).to eq("succeeded")
    expect_settled(again.body.fetch("run_id"))
  end

  describe "the platform daily cap" do
    let(:cap) { E2E::Stack::PLATFORM_DAILY_USD * 1_000_000 }
    let(:filler) { "e2e-platform-fill-#{SecureRandom.hex(6)}" }

    # Fills the ledger to half a dollar under the cap with a reservation for another
    # agent, so one more 1.00 USD reservation would cross it. Released after the example
    # so later specs on the same stack start under the cap again.
    before do
      fake_llm.open_gate("quota-open")
      now = Time.now.utc.iso8601
      used = store.quota_usage(agent: agent, now: now).platform_daily_usd_micros
      filled = store.reserve_quota(agent: Fleet::Contracts::AgentRef.new(team: "e2e", name: "platform-filler"),
                                   run_id: filler, amount_usd_micros: cap - used - 500_000, daily_cap_micros: nil,
                                   monthly_cap_micros: nil, now: now)
      raise "could not fill the platform cap: #{filled.reason}" unless filled.ok
    end

    after { store.settle_quota(run_id: filler, actual_usd_micros: 0) }

    it "refuses non-critical triggers once every agent's spend reaches it but still starts critical ones" do
      fingerprint = "plat-#{SecureRandom.hex(6)}"
      warning = gateway.alertmanager("e2e", "e2e-quota",
                                     alertmanager_payload(fingerprint: "#{fingerprint}-w",
                                                          labels: { "severity" => "warning" }))
      expect(warning.status).to eq(503)
      result = warning.body.fetch("results").first
      expect(result).to include("error" => "quota_exceeded")
      expect(result["reason"])
        .to eq("platform daily cap $10000.000000 exceeded: $9999.500000 used, $1.000000 requested")
      expect(trigger_events(dedupe_key: "alert:#{fingerprint}-w").map(&:accepted)).to eq([false])

      critical = gateway.alertmanager("e2e", "e2e-quota",
                                      alertmanager_payload(fingerprint: "#{fingerprint}-c",
                                                           labels: { "severity" => "critical" }))
      expect(critical.status).to eq(202)
      started = critical.body.fetch("results").first
      run_id = started.fetch("run_id")
      expect(audit_events(run_id).find { |e| e.kind == "trigger_accepted" }.detail).to include("priority" => "critical")
      expect(entry(run_id).attributes).to include("amount_usd_micros" => 1_000_000)
      expect(store.quota_usage(agent: agent, now: Time.now.utc.iso8601).platform_daily_usd_micros).to be > cap

      expect(wait_for_workflow(started.fetch("workflow_id"))["status"]).to eq("succeeded")
      expect_settled(run_id)
    end
  end
end
