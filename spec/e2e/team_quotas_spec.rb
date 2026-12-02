# typed: false
# frozen_string_literal: true

# Team caps (design §13) through the real gateway, workers and Postgres. The stack's
# platform values file (E2E::Stack::TEAMS) caps team e2e-teamcap at 2.50 USD a day with
# critical triggers let through, and e2e-teamstrict at 0.50 USD a day with critical
# triggers refused too. Each agent here is the e2e-quota agent (max_usd 1.00 per run)
# copied into one of those teams without agent quotas, so only the team cap binds.
RSpec.describe "Team quotas end to end", :e2e do
  let(:team) { "e2e-teamcap" }
  let(:strict) { "e2e-teamstrict" }

  before do
    %w[teamcap-a teamcap-b].each { |name| deploy_agent(agent_dir(team, name)) }
    deploy_agent(agent_dir(strict, "teamstrict-a"))
    # A kept stack (FLEET_E2E_KEEP=1) may hold today's entries from an earlier run.
    Registry::QuotaEntry.where(team: [team, strict]).delete_all
    fake_llm.load("quotas")
  end

  # The checked-in e2e-quota agent, copied into `team_name` as `name` without agent quotas.
  define_method(:agent_dir) do |team_name, name|
    dir = File.join(stack.work_dir, "agents", team_name, name)
    FileUtils.rm_rf(dir)
    FileUtils.mkdir_p(File.dirname(dir))
    FileUtils.cp_r(File.join(E2E::Helpers::AGENTS, "e2e-quota"), dir)
    path = File.join(dir, "agent.yaml")
    yaml = YAML.safe_load_file(path)
    yaml["metadata"].merge!("team" => team_name, "name" => name)
    yaml["spec"].delete("quotas")
    File.write(path, YAML.dump(yaml))
    dir
  end

  define_method(:start) do |team_name, name, key|
    gateway.start_run(team_name, name, { "text" => key }, dedupe_key: key)
  end

  define_method(:alert) do |team_name, name, fingerprint|
    gateway.alertmanager(team_name, name, alertmanager_payload(fingerprint: fingerprint,
                                                               labels: { "severity" => "critical" }))
  end

  # Today's team total in the Postgres ledger: settled spend plus open reservations.
  define_method(:team_today) do |team_name|
    today = "#{Time.now.utc.strftime('%Y-%m-%d')}T00:00:00Z"
    Integer(Registry::QuotaEntry.where(team: team_name, created_at: today..).sum(:amount_usd_micros))
  end

  define_method(:team_page) do |team_name|
    headers = { "X-Fleet-Proxy-Secret" => E2E::Stack::UI_PROXY_SECRET, "X-Forwarded-Email" => "lee@example.com",
                "X-Forwarded-Groups" => team_name }
    reply = gateway.get("/ui/teams/#{team_name}", headers: headers)
    expect(reply.status).to eq(200)
    reply.raw
  end

  # The UI's four-decimal rendering, half up, in integers.
  define_method(:usd) do |micros|
    units = (micros + 50) / 100
    "$#{units / 10_000}.#{(units % 10_000).to_s.rjust(4, '0')}"
  end

  define_method(:expect_today_row) do |page, used, cap|
    row = "<td>Today</td><td class=\"num\">#{usd(used)}</td><td>#{used * 100 / cap}% of #{usd(cap)}</td>"
    expect(page[%r{<table class="team-quota">.*?</table>}m]).to include(row)
  end

  it "refuses both agents once their runs reach the team's daily cap, lets a critical alert past, and admits " \
     "again once runs settle" do
    key = "teamcap-#{SecureRandom.hex(6)}"
    first = start(team, "teamcap-a", "#{key}-a1")
    second = start(team, "teamcap-b", "#{key}-b1")
    expect([first.status, second.status]).to eq([202, 202])
    fake_llm.wait_for_requests(2) # both runs held mid-turn: each holds its full 1.00 reservation
    expect(Registry::QuotaEntry.where(team: team).order(:name).pluck(:name, :amount_usd_micros, :settled))
      .to eq([["teamcap-a", 1_000_000, false], ["teamcap-b", 1_000_000, false]])

    reason = "team e2e-teamcap daily quota $2.500000 exceeded: $2.000000 used, $1.000000 requested"
    { "teamcap-a" => "a2", "teamcap-b" => "b2" }.each do |name, suffix|
      refused = start(team, name, "#{key}-#{suffix}")
      expect(refused.status).to eq(503)
      expect(refused.body).to include("error" => "quota_exceeded", "reason" => reason)
      expect(refused.body["usage"]).to include("daily_usd_micros" => 1_000_000, "team_daily_usd_micros" => 2_000_000)
      events = trigger_events(dedupe_key: "#{key}-#{suffix}")
      expect(events.map { |e| [e.accepted, e.reason] }).to eq([[false, "quota_exceeded: #{reason}"]])
      expect(Registry::Run.where(trigger_id: refused.body.fetch("trigger_id")).count).to eq(0)
    end
    expect(fake_llm.requests.size).to eq(2) # the refused triggers never reached the model

    critical = alert(team, "teamcap-a", "#{key}-crit")
    expect(critical.status).to eq(202)
    crit = critical.body.fetch("results").first
    fake_llm.wait_for_requests(3)
    expect(team_today(team)).to eq(3_000_000)

    page = team_page(team)
    expect_today_row(page, 3_000_000, 2_500_000) # 120% of $2.5000
    expect(page).to include("Critical triggers start past the team cap.")
    expect(page[%r{<table class="refusals">.*?</table>}m]).to include(reason)

    fake_llm.open_gate("quota-open")
    [first.body, second.body, crit].each do |body|
      expect(wait_for_workflow(body.fetch("workflow_id"))["status"]).to eq("succeeded")
      run = wait_for_run(body.fetch("run_id"))
      entry = Registry::QuotaEntry.find_by(run_id: run.run_id)
      expect([entry.settled, entry.amount_usd_micros]).to eq([true, run.spend_usd_micros])
      expect(run.spend_usd_micros).to eq(store.spend_for_run(run.run_id)).and be_between(1, 500_000)
    end
    settled = team_today(team)
    expect(settled).to be < 1_500_000

    again = start(team, "teamcap-b", "#{key}-b3")
    expect(again.status).to eq(202)
    expect(wait_for_workflow(again.body.fetch("workflow_id"))["status"]).to eq("succeeded")
    expect_today_row(team_page(team), team_today(team), 2_500_000)
  end

  it "refuses critical alerts at the cap of a team with critical_bypass: false" do
    fake_llm.open_gate("quota-open")
    reason = "team e2e-teamstrict daily quota $0.500000 exceeded: $0.000000 used, $1.000000 requested"
    fingerprint = "strict-#{SecureRandom.hex(6)}"
    critical = alert(strict, "teamstrict-a", fingerprint)
    expect(critical.status).to eq(503)
    expect(critical.body.fetch("results").first).to include("error" => "quota_exceeded", "reason" => reason)
    expect(trigger_events(dedupe_key: "alert:#{fingerprint}").map(&:accepted)).to eq([false])
    expect(Registry::QuotaEntry.where(team: strict).count).to eq(0)
    page = team_page(strict)
    expect(page).to include("Critical triggers are refused at the team cap too.").and include(reason)
  end

  describe "concurrent reservations across a team's agents" do
    let(:race_team) { "e2e-race-#{SecureRandom.hex(4)}" }

    after { Registry::QuotaEntry.where(team: race_team).delete_all }

    # `count` threads, alternating between two agents of the team, reserve 1.00 USD each at
    # once; returns how many the ledger admitted.
    define_method(:race) do |count, round, **caps|
      agents = %w[race-a race-b].map { |name| Fleet::Contracts::AgentRef.new(team: race_team, name: name) }
      gate = Queue.new
      now = Time.now.utc.iso8601
      threads = Array.new(count) do |i|
        Thread.new do
          gate.pop
          Registry::QuotaEntry.connection_pool.with_connection do
            store.reserve_quota(agent: agents[i % 2], run_id: "#{race_team}-#{round}-#{i}",
                                amount_usd_micros: 1_000_000, daily_cap_micros: nil, monthly_cap_micros: nil,
                                now: now, **caps)
          end
        end
      end
      count.times { gate << :go }
      decisions = threads.map(&:value)
      # every refusal saw the cap already full: one reason, naming the full amount
      expect(decisions.reject(&:ok).map(&:reason).uniq.size).to eq(1)
      decisions.count(&:ok)
    end

    it "admits exactly the daily cap, then exactly the monthly cap, whatever the interleaving" do
      expect(race(40, "d", team_daily_cap_micros: 10_000_000)).to eq(10)
      expect(team_today(race_team)).to eq(10_000_000)
      expect(Registry::QuotaEntry.where(team: race_team).distinct.pluck(:name).sort).to eq(%w[race-a race-b])

      expect(race(40, "m", team_monthly_cap_micros: 15_000_000)).to eq(5)
      expect(Integer(Registry::QuotaEntry.where(team: race_team).sum(:amount_usd_micros))).to eq(15_000_000)
      expect(Registry::Counter.where(key: "quota:team:#{race_team}").count).to eq(1)
    end
  end
end
