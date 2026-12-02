# typed: false
# frozen_string_literal: true

# The agent catalog in the web UI (design §17) on the real Rails server and Postgres. Team
# `catalog` has catalog-triage (v1 live, v2 a hand-decided 10% canary) and catalog-fanout
# (subagents, a kv credential behind the Loki server, OpenAPPA in enforce mode). One
# triage run goes through the gateway on the stable arm; the index's search and filters,
# its newest-run and spend columns (the latter against the ledger, in integer micro-USD),
# and both agent pages are then read over HTTP behind the OIDC proxy.
RSpec.describe "agent catalog end to end", :e2e do
  let(:triage) { Fleet::Contracts::AgentRef.new(team: "catalog", name: "catalog-triage") }

  # Headers an OIDC proxy forwards for `user` in `groups`.
  define_method(:as_user) do |user, groups|
    { "X-Fleet-Proxy-Secret" => E2E::Stack::UI_PROXY_SECRET, "X-Forwarded-Email" => user,
      "X-Forwarded-Groups" => groups.join(",") }
  end

  define_method(:member) { as_user("cara@example.com", ["catalog"]) }

  # GET a UI page as a catalog team member (or `headers`); returns [status, html].
  define_method(:ui) do |path, headers = member|
    reply = gateway.get(path, headers: headers)
    [reply.status, CGI.unescapeHTML(reply.raw.dup.force_encoding(Encoding::UTF_8))]
  end

  # The UI's four-decimal rendering, half up, in integers.
  define_method(:usd) do |micros|
    units = (micros + 50) / 100
    "$#{units / 10_000}.#{(units % 10_000).to_s.rjust(4, '0')}"
  end

  # The agent names an index page lists, in order.
  define_method(:listed) do |html|
    html.scan(%r{<a href="/ui/agents/catalog/([a-z-]+)">\1</a>}).flatten
  end

  # A dedupe key the router sends to the stable arm of the rollout.
  define_method(:stable_key) do |rollout|
    (1..200).map { |i| "catalog-#{SecureRandom.hex(4)}-#{i}" }.find { |k| !Fleet::Rollout::Router.candidate?(rollout, k) }
  end

  it "finds deployed agents by team, text, trigger, and tool, and shows what each does and may do" do
    v1 = deploy_agent("catalog-triage")
    v2 = deploy_agent("catalog-triage-v2")
    deploy_agent("catalog-fanout")
    rollout = store.releases.active_rollout(triage)
    expect(rollout.candidate_bundle_hash).to eq(v2.bundle_hash)
    expect(store.find_agent_version(triage).bundle_hash).to eq(v1.bundle_hash)

    fake_llm.load("catalog")
    reply = gateway.start_run("catalog", "catalog-triage", { "text" => "catalog" }, dedupe_key: stable_key(rollout))
    expect(reply.status).to eq(202), reply.body.inspect
    expect(wait_for_workflow(reply.body.fetch("workflow_id"))["status"]).to eq("succeeded")
    run_id = reply.body.fetch("run_id")
    expect(run_row(run_id).bundle_hash).to eq(v1.bundle_hash)
    ledger = Registry::Cost.where(team: "catalog", name: "catalog-triage").sum(:cost_usd_micros)
    expect(ledger).to be_positive

    # The index: team catalog grouped under its heading, the canary, the run, the spend.
    status, index = ui("/ui/agents?team=catalog")
    expect(status).to eq(200)
    expect(listed(index)).to eq(%w[catalog-fanout catalog-triage])
    expect(index).to include('<h2 id="team-catalog"><a href="/ui/teams/catalog">catalog</a></h2>')
    row = index[%r{<tr>\s*<td>\s*<a href="/ui/agents/catalog/catalog-triage">.*?</tr>}m]
    expect(row).to include("Triage catalog alerts for the payments team.").and include("@catalog-oncall")
    expect(row).to include("10% → #{v2.bundle_hash[0, 19]}").and include("alertmanager, api")
    expect(row).to include(%(href="/ui/runs/#{run_id}")).and include('badge-succeeded">succeeded<')
    expect(row).to include(%(<td class="num">#{usd(ledger)}</td>))
    fanout_row = index[%r{<tr>\s*<td>\s*<a href="/ui/agents/catalog/catalog-fanout">.*?</tr>}m]
    expect(fanout_row).to include("never").and include("loki, loki__query").and include("$0.0000")

    # Search and filters.
    {
      "?q=PAYMENTS+team" => %w[catalog-triage], "?q=fanout" => %w[catalog-fanout],
      "?q=catalog-oncall" => %w[catalog-fanout catalog-triage], "?q=default-smart" => %w[catalog-fanout],
      "?trigger=alertmanager&team=catalog" => %w[catalog-triage], "?tool=loki" => %w[catalog-fanout],
      "?q=loki__query+alertmanager" => []
    }.each do |query, names|
      expect(listed(ui("/ui/agents#{query}").last)).to eq(names), query
    end

    # Team scoping: another team neither lists nor opens the catalog team's agents.
    outsider = as_user("pat@example.com", ["payments"])
    expect(listed(ui("/ui/agents", outsider).last)).to eq([])
    expect(ui("/ui/agents/catalog/catalog-triage", outsider).first).to eq(403)

    # The triage page: what it does, its versions and canary, and the run.
    status, page = ui("/ui/agents/catalog/catalog-triage")
    expect(status).to eq(200)
    expect(page).to include("version marker CATALOG-TRIAGE-V1").and include("@catalog-oncall")
    expect(page).not_to include("# Fleet platform conventions")
    expect(page).to include(%(<td>alertmanager</td><td class="mono">{"match":{"labels":{"namespace":"catalog"}}))
    expect(page).to include("<h2>Canary</h2>").and include("10% of triggers go to").and include("Decided by hand only")
    expect(page).to include("<td>active</td>").and include("<td>canary candidate</td>")
    expect(page).to include("<td class=\"mono\">#{rollout.id}</td>").and include("$5.0000/day")
    expect(page).to include("badge-appa-observe\">observe</span>").and include("Cannot spawn subagents.")
    expect(page).to include(%(href="/ui/runs/#{run_id}"))
    expect(ui("/ui/runs/#{run_id}").first).to eq(200)

    # The fan-out page: subagents, the Loki server and its credential by name only.
    status, fanout = ui("/ui/agents/catalog/catalog-fanout")
    expect(status).to eq(200)
    expect(fanout).to include(%(href="/ui/agents/catalog/catalog-triage">catalog/catalog-triage</a>))
    expect(fanout).to include("each gets at most 25% of the remaining budget")
    expect(fanout).to include("<td class=\"mono\">loki-token</td><td>kv</td>").and include('{"tenant":"catalog"}')
    expect(fanout).to include("badge-appa-enforce\">enforce</span>").and include("default-smart → ")
    expect(fanout).not_to include("secret/fleet/e2e/catalog-fanout/loki")
    expect(fanout).not_to include("credential.loki-token")
  end
end
