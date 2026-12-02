# typed: false
# frozen_string_literal: true

require "fleet/money"

# Chargeback end to end (design §13 "Chargeback"): real runs in two teams, one of them a
# parent in e2e-cb-alpha that delegates to an e2e-cb-beta agent, land in the Postgres cost
# ledger; the spec moves their rows into two past months (a run's month is when its ledger
# rows were written, and only a month that has ended can close), closes the first month
# through the gateway's API twice at once, and checks every statement against SUM over the
# ledger to the micro-dollar: the child's spend is charged to the parent's team, e2e-cb-alpha
# books to its cost center and e2e-cb-beta's spend shows as unmapped. The control worker
# pushes each closed statement to the fake finance intake once; a ledger row that lands in
# the closed month afterwards changes nothing there and is billed by the next close as an
# adjustment, whose push survives a lost reply by redelivering under the same key.
RSpec.describe "Chargeback end to end", :e2e do
  let(:alpha) { "e2e-cb-alpha" }
  let(:beta) { "e2e-cb-beta" }
  let(:jan) { "2025-01" }
  let(:feb) { "2025-02" }
  let(:api) { { "Authorization" => "Bearer #{E2E::Stack::WEBHOOK_SECRETS.fetch('api')}" } }

  before do
    deploy_agent(agent_dir("e2e-sub-child", beta, "cb-child"))
    deploy_agent(agent_dir("e2e-sub-parent", alpha, "cb-parent") do |yaml|
      yaml["spec"]["subagents"]["allowed"] = ["#{beta}/cb-child"]
    end)
    # The two months are this spec's alone; a kept stack (FLEET_E2E_KEEP=1) may hold them.
    Registry::Cost.where(created_at: ..."2025-03-01T00:00:00Z").delete_all
    Registry::ChargebackStatement.where(period: [jan, feb]).delete_all
    Registry::ChargebackPeriod.where(period: [jan, feb]).delete_all
    fake_llm.load("chargeback")
  end

  # A checked-in agent copied into `team` as `name`; the block may change its agent.yaml.
  define_method(:agent_dir) do |source, team, name, &edit|
    dir = File.join(stack.work_dir, "agents", team, name)
    FileUtils.rm_rf(dir)
    FileUtils.mkdir_p(File.dirname(dir))
    FileUtils.cp_r(File.join(E2E::Helpers::AGENTS, source), dir)
    path = File.join(dir, "agent.yaml")
    yaml = YAML.safe_load_file(path)
    yaml["metadata"].merge!("team" => team, "name" => name)
    edit&.call(yaml)
    File.write(path, YAML.dump(yaml))
    dir
  end

  # Starts a run through the API and waits for it to succeed; its run id.
  define_method(:run_to_end) do |team, name, text|
    reply = gateway.start_run(team, name, { "text" => text }, dedupe_key: "#{text}-#{SecureRandom.hex(4)}")
    expect(reply.status).to eq(202)
    expect(wait_for_workflow(reply.body.fetch("workflow_id"))).to include("status" => "succeeded")
    reply.body.fetch("run_id")
  end

  # Moves the ledger rows of the run trees rooted at `run_ids` to noon on `day`.
  define_method(:backdate) do |run_ids, day|
    Registry::Cost.where(root_run_id: run_ids).update_all(created_at: "#{day}T12:00:00Z") # rubocop:disable Rails/SkipsModelValidations
  end

  # SUM(cost_usd_micros) per root run's team over a month, straight from the ledger.
  define_method(:ledger_by_team) do |period|
    from = "#{period}-01T00:00:00Z"
    to = Fleet::Chargeback::Period.parse(period).ends_at
    Registry::Cost.joins("JOIN runs roots ON roots.run_id = costs.root_run_id")
                  .where(created_at: from...to).group("roots.team").sum(:cost_usd_micros)
                  .transform_values { |micros| Integer(micros) }
  end

  define_method(:micros_of) { |scope| Integer(scope.sum(:cost_usd_micros)) }

  define_method(:close) do |period|
    gateway.post("/api/chargeback/periods/#{period}/close", { "actor" => "e2e-finance-ops" }, headers: api)
  end

  define_method(:statements) do |period|
    reply = gateway.get("/api/chargeback/statements?period=#{period}", headers: api)
    expect(reply.status).to eq(200)
    reply.body
  end

  # The statements of `period` the fake finance intake booked, once both have arrived.
  define_method(:booked) do |period|
    E2E.wait_until(timeout_ms: 30_000, interval_ms: 200, message: "the #{period} statements at the finance intake") do
      mine = fake_finance.booked.select { |b| b["statement"]["period"] == period }
      mine if mine.size == 2
    end
  end

  it "bills two teams' runs, subagent included, to the micro-dollar, and pushes each closed statement once" do
    parent = run_to_end(alpha, "cb-parent", "CB-PARENT one")
    child = store.child_runs(parent).first
    expect(child.agent.to_s).to eq("#{beta}/cb-child")
    solo = run_to_end(beta, "cb-child", "CB-SOLO one")
    backdate([parent, solo], "2025-01-20")
    ledger = ledger_by_team(jan)
    expect(ledger.keys).to contain_exactly(alpha, beta)
    child_micros = micros_of(Registry::Cost.where(run_id: child.run_id))
    expect(child_micros).to be_positive

    # Two closes at once: one closes the month, the other answers the same statements.
    replies = [Thread.new { close(jan) }, Thread.new { close(jan) }].map(&:value)
    expect(replies.map(&:status)).to contain_exactly(201, 200)
    closed = replies.first.body
    expect(replies.last.body["statements"]).to eq(closed["statements"])
    expect(Registry::AuditEvent.where(kind: "chargeback.closed").count { |e| e.detail.include?("\"#{jan}\"") }).to eq(1)

    expect(closed).to include("status" => "closed", "period" => jan, "closed_by" => "api:e2e-finance-ops",
                              "total_usd_micros" => ledger.values.sum, "ledger_usd_micros" => ledger.values.sum,
                              "reconciled" => true, "adjustments_usd_micros" => 0)
    by_team = closed["statements"].index_by { |s| s["team"] }
    expect(by_team.keys).to eq([alpha, beta])
    expect(by_team.transform_values { |s| s["total_usd_micros"] }).to eq(ledger)
    # The child's spend is the parent's team's, under the parent agent, spent by the child.
    delegated = by_team[alpha]["lines"].select { |l| l["spent_by"] == "#{beta}/cb-child" }
    expect(delegated.sum { |l| l["cost_usd_micros"] }).to eq(child_micros)
    expect(delegated.pluck("agent").uniq).to eq(["cb-parent"])
    expect(by_team[alpha]["lines"].pluck("cost_center").uniq).to eq(["CC-ALPHA"])
    expect(by_team[alpha]["unmapped_usd_micros"]).to eq(0)
    expect(by_team[beta]["unmapped_usd_micros"]).to eq(ledger.fetch(beta))
    expect(by_team[beta]["lines"].pluck("spent_by").uniq).to eq(["#{beta}/cb-child"])
    expect(Registry::Cost.where(root_run_id: [parent, solo]).distinct.pluck(:billed_period)).to eq([jan])

    # The CSV adds up to the same ledger total, with exact decimals.
    csv = gateway.get("/api/chargeback/statements.csv?period=#{jan}", headers: api)
    expect(csv.status).to eq(200)
    expect(csv.headers["content-type"]).to start_with("text/csv")
    header, *rows = csv.raw.split("\r\n").map { |line| line.split(",", -1) }
    micros = rows.map { |row| Integer(row[header.index("cost_usd_micros")]) }
    expect(micros.sum).to eq(ledger.values.sum)
    expect(rows.pluck(header.index("cost_usd"))).to eq(micros.map { |m| Fleet::Money.decimal_usd(m) })

    # Each closed statement reaches the finance intake once, as stored, and is audited once.
    stored = Registry::ChargebackStatement.where(period: jan).order(:team).to_a
    jan_booked = booked(jan).sort_by { |b| b["statement"]["team"] }
    expect(jan_booked.pluck("digest")).to eq(stored.map(&:digest))
    expect(jan_booked.pluck("statement")).to eq(stored.map { |s| JSON.parse(s.document) })
    expect(jan_booked.pluck("idempotency_key"))
      .to eq(["fleet-chargeback-#{jan}-#{alpha}-v1", "fleet-chargeback-#{jan}-#{beta}-v1"])
    sleep 1 # a few more passes: nothing may go twice
    keys = fake_finance.deliveries.pluck("idempotency_key").select { |k| k.include?(jan) }
    expect(keys.tally.values).to eq([1, 1])
    exported = Registry::AuditEvent.where(kind: "chargeback.exported").map { |e| JSON.parse(e.detail) }
    expect(exported.select { |d| d["period"] == jan }.pluck("statement_id")).to match_array(stored.map(&:id))

    # The SIEM gets the close; the team's page shows the statement.
    E2E.wait_until(timeout_ms: 30_000, interval_ms: 500, message: "the chargeback close at the SIEM") do
      fake_siem.events.find { |e| e["kind"] == "chargeback.closed" && e.dig("detail", "period") == jan }
    end
    page = gateway.get("/ui/chargeback/#{alpha}?period=#{jan}",
                       headers: { "X-Fleet-Proxy-Secret" => E2E::Stack::UI_PROXY_SECRET,
                                  "X-Forwarded-Email" => "fin@example.com", "X-Forwarded-Groups" => alpha })
    expect(page.status).to eq(200)
    expect(page.raw).to include("CC-ALPHA", "#{beta}/cb-child", "Download CSV")

    # A late ledger row of January: the closed statement does not move; February bills it.
    late = run_to_end(beta, "cb-child", "CB-SOLO late")
    backdate([late], "2025-01-31")
    late_micros = micros_of(Registry::Cost.where(root_run_id: late))
    expect(statements(jan)["statements"]).to eq(closed["statements"])
    february = run_to_end(alpha, "cb-parent", "CB-PARENT two")
    backdate([february], "2025-02-03")
    feb_ledger = ledger_by_team(feb)

    # The intake books February's first statement but its reply is lost: the push sends it
    # again under the same key, and the intake keeps one.
    fake_finance.lose_replies!(1)
    reply = close(feb)
    expect(reply.status).to eq(201)
    feb_closed = reply.body
    expect(feb_closed).to include("total_usd_micros" => feb_ledger.values.sum + late_micros,
                                  "adjustments_usd_micros" => late_micros, "reconciled" => true)
    feb_by_team = feb_closed["statements"].index_by { |s| s["team"] }
    expect(feb_by_team[alpha]["total_usd_micros"]).to eq(feb_ledger.fetch(alpha))
    adjustment = feb_by_team[beta]["lines"]
    expect(adjustment.map { |l| [l["origin_period"], l["adjustment"]] }.uniq).to eq([[jan, true]])
    expect(adjustment.sum { |l| l["cost_usd_micros"] }).to eq(late_micros)
    expect(Registry::Cost.where(root_run_id: late).distinct.pluck(:billed_period)).to eq([feb])

    booked(feb)
    first_key = "fleet-chargeback-#{feb}-#{alpha}-v1"
    statuses = E2E.wait_until(timeout_ms: 30_000, interval_ms: 200, message: "the redelivery of #{first_key}") do
      list = fake_finance.deliveries.select { |d| d["idempotency_key"] == first_key }.pluck("status")
      list if list.size >= 2
    end
    expect(statuses).to eq([504, 200])
    expect(fake_finance.booked.count { |b| b["idempotency_key"] == first_key }).to eq(1)
    feb_ids = Registry::ChargebackStatement.where(period: feb).pluck(:id)
    exported = Registry::AuditEvent.where(kind: "chargeback.exported").map { |e| JSON.parse(e.detail) }
    expect(exported.select { |d| d["period"] == feb }.pluck("statement_id")).to match_array(feb_ids)
  ensure
    fake_finance.lose_replies!(0)
  end
end
