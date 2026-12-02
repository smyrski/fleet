# typed: false
# frozen_string_literal: true

# The web UI (design §17) on the real Rails server and Postgres, after a run the fake LLM
# completed: the run list, the transcript, and every cost view agree with the ledger rows
# the brain wrote, in integer micro-USD; and team visibility (design §16) holds behind the
# OIDC proxy the stack runs the UI with (E2E::Stack::UI_PROXY_SECRET).
RSpec.describe "Web UI end to end", :e2e do
  before { deploy_agent("e2e-echo") }

  # Headers an OIDC proxy forwards for `user` in `groups`.
  define_method(:as_user) do |user, groups|
    { "X-Fleet-Proxy-Secret" => E2E::Stack::UI_PROXY_SECRET, "X-Forwarded-Email" => user,
      "X-Forwarded-Groups" => groups.join(",") }
  end

  # GET a UI page; returns [status, html].
  define_method(:ui) do |path, headers|
    reply = gateway.get(path, headers: headers)
    [reply.status, reply.raw]
  end

  # The UI's four-decimal rendering, half up, in integers.
  define_method(:usd) do |micros|
    units = (micros + 50) / 100
    "$#{units / 10_000}.#{(units % 10_000).to_s.rjust(4, '0')}"
  end

  # The ledger total of the rows in `scope` (a team, or a team and agent name) for today
  # and this month, as the UI renders them. Rows are filtered on parsed times rather than
  # strings, so the UI's ISO-string comparison in SQL is checked against time arithmetic.
  define_method(:ledger_spend) do |scope|
    now = Time.now.utc
    rows = Registry::Cost.where(scope).pluck(:created_at, :cost_usd_micros).map { |at, m| [Time.iso8601(at), m] }
    [Time.utc(now.year, now.month, now.day), Time.utc(now.year, now.month, 1)].map do |since|
      usd(rows.select { |at, _| at >= since }.sum { |_, m| m })
    end
  end

  # Other specs run other agents in team e2e, and a run they left behind may still be
  # writing cost rows, so the page and the ledger are read together until they agree
  # (or the attempts run out and the spec reports the last pair).
  define_method(:shown_and_ledger) do |scope, &shown|
    pair = nil
    5.times do
      pair = [shown.call, ledger_spend(scope)]
      break if pair.first == pair.last

      sleep 1
    end
    pair
  end

  define_method(:card) do |body, label|
    body[%r{<div class="value">(\$[\d.]+)</div><div class="label">#{label}</div>}, 1]
  end

  it "shows a completed run's transcript and costs consistently on every page" do
    fake_llm.load("echo_then_answer")
    reply = gateway.start_run("e2e", "e2e-echo", { "text" => "web ui" })
    expect(reply.status).to eq(202)
    expect(wait_for_workflow(reply.body.fetch("workflow_id"))["status"]).to eq("succeeded")
    run_id = reply.body.fetch("run_id")
    member = as_user("dana@example.com", ["e2e"])

    status, list = ui("/ui/runs?team=e2e", member)
    expect(status).to eq(200)
    expect(list).to include(%(href="/ui/runs/#{run_id}")).and include('badge-succeeded">succeeded<')

    rows = costs(run_id)
    expect(rows.size).to eq(2)
    row_micros = rows.map { |r| r.fetch("cost_usd_micros") }
    expect(row_micros).to all(be_an(Integer).and(be_positive))

    status, body = ui("/ui/runs/#{run_id}", member)
    expect(status).to eq(200)
    expect(body).to include("Trigger source: api").and include("Checking the alert.")
    expect(body).to include("<strong class=\"mono\">scripts__echo</strong>").and include("E2E ALERT")
    expect(body).to include("Echo returned E2E ALERT.").and include("2 turns, 1 tool calls")

    # The brain recorded the call (registry.record_tool_calls), so the transcript shows its
    # turn and status and the tool-call table lists it with the policy decision.
    record = store.find_tool_call(Registry::ToolCall.where(run_id: run_id).sole.idempotency_key)
    expect(record.to_h).to include("turn" => 1, "status" => "finished", "result_status" => "ok", "source" => "scripts",
                                   "server" => "scripts")
    expect(record.call.to_h).to include("name" => "scripts__echo", "arguments" => { "text" => "e2e alert" })
    summary = %r{<span class="mono">#{record.call.id}</span>\s*· turn 1 · finished \(ok\)}
    expect(body.dup.force_encoding(Encoding::UTF_8)).to match(summary)
    table = body[%r{<h2>Tool calls</h2>.*?</table>}m].to_s
    expect(table).to include("<td class=\"num\">1</td>").and include("scripts__echo({&quot;text&quot;:&quot;e2e alert")
    expect(table).to include("<td>finished (ok)</td>").and include("allow by #{record.decision.source}")
    expect(table).to include("<th>Source</th><th>Server</th>")
    expect(table).to match(%r!alert&quot;\}\)</td>\s*<td>scripts</td>\s*<td class="mono">scripts</td>!)
    cost_rows = body.scan(%r{<td class="num">(\d+)</td>\s*<td>anthropic/claude-sonnet-4-5[^<]*</td>}).flatten
    expect(cost_rows).to eq(%w[1 2])
    row_micros.each { |m| expect(body).to include(%(<td class="num">#{usd(m)}</td>)) }
    expect(body).to match(%r{<th colspan="8">Total</th>\s*<th class="num">#{Regexp.escape(usd(row_micros.sum))}</th>})
    expect(body).to include("#{usd(row_micros.sum)} in the ledger for the run and every subagent below it")

    expect(ledger_spend(team: "e2e", name: "e2e-echo").first).not_to eq("$0.0000")
    { "/ui/agents/e2e/e2e-echo" => { team: "e2e", name: "e2e-echo" }, "/ui/teams/e2e" => { team: "e2e" } }
      .each do |path, scope|
        expect(ui(path, member)).to match([200, include(run_id)])
        shown, ledger = shown_and_ledger(scope) do
          page = ui(path, member).last
          [card(page, "spend today"), card(page, "spend this month")]
        end
        expect(shown).to eq(ledger), path
      end

    cells = %r{<a href="/ui/teams/e2e">e2e</a></td>\s*<td class="num">(\$[\d.]+)</td>\s*<td class="num">(\$[\d.]+)</td>}
    shown, ledger = shown_and_ledger(team: "e2e") { ui("/ui/spend", member).last.match(cells)&.captures }
    expect(shown).to eq(ledger)
  end

  it "lets the run's team in through the OIDC proxy and keeps other teams out" do
    fake_llm.load("echo_then_answer")
    reply = gateway.start_run("e2e", "e2e-echo", { "text" => "rbac" })
    wait_for_workflow(reply.body.fetch("workflow_id"))
    run_id = reply.body.fetch("run_id")

    expect(ui("/ui/runs/#{run_id}", as_user("dana@example.com", ["e2e"])).first).to eq(200)
    expect(ui("/ui/runs/#{run_id}", as_user("ops@example.com", ["platform"])).first).to eq(200)

    outsider = as_user("pat@example.com", ["payments"])
    expect(ui("/ui/runs/#{run_id}", outsider)).to match([403, include("pat@example.com cannot view team e2e")])
    expect(ui("/ui/teams/e2e", outsider).first).to eq(403)
    expect(ui("/ui/runs", outsider).last).not_to include(run_id)

    forged = as_user("dana@example.com", ["e2e"]).merge("X-Fleet-Proxy-Secret" => "guess")
    expect(ui("/ui/runs/#{run_id}", forged).first).to eq(401)
  end
end
