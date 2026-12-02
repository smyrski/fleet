# typed: false
# frozen_string_literal: true

require "fileutils"
require "securerandom"
require "vault"
require "yaml"

# A `database` trigger end to end (design §7.4): the control worker leases a dynamic user
# from dev Vault's database secrets engine, polls `payment_retries` in source-db, and posts
# one event per row to the real gateway, which starts the runs. The spec drives the ticks by
# starting DatabasePollWorkflow on Temporal itself (the trigger's own schedule is 24h) and
# checks what the gateway and the poller wrote to the control-plane Postgres.
#
# Needs Vault for the credential: run with FLEET_E2E_VAULT=1.
RSpec.describe "Database trigger end to end", :e2e do
  let(:agent_name) { "e2e-dbpoll-#{SecureRandom.hex(3)}" }
  let(:key) { "fleet-dbpoll:e2e/#{agent_name}:0" }
  let(:times) do
    { "a" => "2026-11-01 10:00:00.111111+00", "b" => "2026-11-01 10:00:01.222222+00",
      "c" => "2026-11-01 10:00:02.333333+00", "d" => "2026-11-01 10:00:04.444444+00" }
  end
  let(:ids) { {} } # merchant => payment_retries.id

  before do
    skip "database triggers lease credentials from Vault: run with FLEET_E2E_VAULT=1" unless stack.vault?

    seed_source_table
    configure_vault_database
    deploy_agent(agent_dir)
    fake_llm.load("database_rows")
  end

  it "admits rows up to max_parallel, resumes from the cursor, and starts one run per new row" do
    # The sync (also on its own one-minute schedule) gives the trigger its 24h schedule.
    temporal.execute_workflow("DatabasePollerSyncWorkflow", {}, id: "#{agent_name}-sync", task_queue: "control")
    expect(schedule_intervals).to eq([86_400])

    # Tick 1: a and b start runs (held at the fake LLM's gate), c hits max_parallel (2).
    expect(tick(1)).to include("rows" => 3, "emitted" => 2, "deferred" => true, "cursor" => times["b"])
    expect(events.map { |e| [e.event.dedupe_key, e.accepted, e.reason] }).to contain_exactly(
      ["db:0:#{ids['m-a']}", true, ""], ["db:0:#{ids['m-b']}", true, ""],
      ["db:0:#{ids['m-c']}", false, "max_parallel (2) reached for e2e/#{agent_name}"]
    )
    expect(runs.size).to eq(2)
    expect(runs.pluck("status")).to all(satisfy { |s| %w[pending running].include?(s) })
    expect(cursor).to include("value" => times["b"], "version" => 1)

    fake_llm.open_gate("db-rows")
    first_runs = runs.pluck("run_id")
    first_runs.each { |run_id| expect(wait_for_run(run_id).status).to eq("succeeded") }
    expect(transcript(first_runs.first)[1].content).to include("Trigger source: database", key)

    # Tick 2: c is picked up again and admitted now that the first runs are done.
    expect(tick(2)).to include("rows" => 1, "emitted" => 1, "deferred" => false, "cursor" => times["c"])
    expect(events.find { |e| e.event.dedupe_key == "db:0:#{ids['m-c']}" }.accepted).to be(true)
    expect(runs.size).to eq(3)
    expect(cursor).to include("value" => times["c"], "version" => 2)

    # Tick 3: nothing new; the cursor is not rewritten.
    expect(tick(3)).to include("rows" => 0, "emitted" => 0, "cursor" => times["c"])
    expect(cursor).to include("value" => times["c"], "version" => 2)

    # A new exhausted row starts exactly one run.
    insert_retry("m-d", "exhausted", times["d"])
    expect(tick(4)).to include("rows" => 1, "emitted" => 1, "cursor" => times["d"])
    expect(runs.size).to eq(4)
    expect(events.select(&:accepted).map { |e| e.event.dedupe_key })
      .to match_array(%w[m-a m-b m-c m-d].map { |m| "db:0:#{ids[m]}" })
    expect(cursor).to include("value" => times["d"], "version" => 3)
    runs.each { |r| expect(wait_for_run(r["run_id"]).status).to eq("succeeded") }
  end

  it "starts nothing for rows a crashed tick re-sends after their runs finished" do
    expect(tick(1)).to include("rows" => 3, "emitted" => 2, "deferred" => true) # c waits for a slot
    fake_llm.open_gate("db-rows")
    runs.each { |r| expect(wait_for_run(r["run_id"]).status).to eq("succeeded") }
    expect(tick(2)).to include("rows" => 1, "emitted" => 1, "cursor" => times["c"])
    owners = runs.to_h { |r| [r["trigger_id"], r["run_id"]] } # event id => run id
    expect(owners.size).to eq(3)
    owners.each_value { |run_id| expect(wait_for_run(run_id).status).to eq("succeeded") }

    # A tick that sent b and c and then died before saving its cursor: the cursor is still
    # at a, so the next tick re-sends both rows with the same event ids.
    rewound = Fleet::Registry::CursorRecord.new(key: key, value: times["a"], updated_at: Time.now.utc.iso8601)
    expect(store.put_cursor(rewound, expected_version: cursor.fetch("version"))).to be(true)
    expect(tick(3)).to include("rows" => 2, "emitted" => 2, "deferred" => false, "cursor" => times["c"])

    expect(runs.size).to eq(3) # no new run in Postgres
    resent_keys = %w[m-b m-c].map { |m| "db:0:#{ids[m]}" }
    resent = events.select { |e| resent_keys.include?(e.event.dedupe_key) }
    expect(resent.size).to eq(2)
    expect(resent.map { |e| [e.accepted, e.reason, e.run_id == owners[e.event.id]] })
      .to all(eq([true, "duplicate_event", true]))
    receipts = Registry::TriggerReceipt.where(team: "e2e", name: agent_name).to_h { |r| [r.event_id, r.run_id] }
    expect(receipts).to eq(owners)
    resent.each do |e|
      expect(audit_events(e.run_id).map(&:kind)).to include("trigger_accepted", "trigger_duplicate_event")
    end
    expect(cursor).to include("value" => times["c"])
  end

  # ---- helpers

  define_method(:seed_source_table) do
    source_db.exec("DROP TABLE IF EXISTS payment_retries")
    source_db.exec("CREATE TABLE payment_retries (id bigserial PRIMARY KEY, merchant_id text NOT NULL, " \
                   "status text NOT NULL, failed_at timestamptz NOT NULL)")
    insert_retry("m-a", "exhausted", times["a"])
    insert_retry("m-b", "exhausted", times["b"])
    insert_retry("m-c", "exhausted", times["c"])
    insert_retry("m-pending", "pending", "2026-11-01 10:00:03+00") # never matches the query
  end

  define_method(:insert_retry) do |merchant, status, failed_at|
    row = source_db.exec_params("INSERT INTO payment_retries (merchant_id, status, failed_at) VALUES ($1, $2, $3) " \
                                "RETURNING id", [merchant, status, failed_at]).first
    ids[merchant] = row.fetch("id")
  end

  # Dev Vault's database engine, connected to source-db over the compose network, with a
  # role whose users may only read payment_retries.
  define_method(:configure_vault_database) do
    vault = Vault::Client.new(address: stack.vault_url, token: "root")
    begin
      vault.sys.mount("database", "database")
    rescue Vault::HTTPClientError => e
      raise unless e.message.include?("path is already in use")
    end
    vault.logical.write("database/config/e2e-source",
                        plugin_name: "postgresql-database-plugin", allowed_roles: "e2e-dbpoll-ro",
                        connection_url: "postgresql://{{username}}:{{password}}@source-db:5432/source?sslmode=disable",
                        username: "source", password: "source")
    vault.logical.write("database/roles/e2e-dbpoll-ro",
                        db_name: "e2e-source", default_ttl: "5m", max_ttl: "10m",
                        creation_statements: [
                          "CREATE ROLE \"{{name}}\" WITH LOGIN PASSWORD '{{password}}' VALID UNTIL '{{expiration}}';",
                          "GRANT SELECT ON payment_retries TO \"{{name}}\";"
                        ])
  end

  # The checked-in agent, copied with a fresh name and `target` on this stack's source-db.
  define_method(:agent_dir) do
    dir = File.join(stack.work_dir, "agents", agent_name)
    FileUtils.rm_rf(dir)
    FileUtils.mkdir_p(File.dirname(dir))
    FileUtils.cp_r(File.join(E2E::Helpers::AGENTS, "e2e-dbpoll"), dir)
    path = File.join(dir, "agent.yaml")
    yaml = YAML.safe_load_file(path)
    yaml["metadata"]["name"] = agent_name
    yaml["spec"]["triggers"][0]["target"] =
      "postgres://127.0.0.1:#{stack.ports.fetch('source-db')}/source?sslmode=disable"
    File.write(path, YAML.dump(yaml))
    dir
  end

  define_method(:tick) do |n|
    temporal.execute_workflow("DatabasePollWorkflow", { "team" => "e2e", "name" => agent_name, "index" => 0 },
                              id: "#{agent_name}-tick-#{n}", task_queue: "control")
  end

  define_method(:events) do
    trigger_events.select { |e| e.event.agent.name == agent_name && e.event.source == "database" }
  end

  define_method(:runs) do
    Registry::Run.where(team: "e2e", name: agent_name).order(:started_at, :run_id).map(&:attributes)
  end

  define_method(:cursor) do
    Registry::Cursor.find_by(key: key)&.attributes
  end

  define_method(:schedule_intervals) do
    temporal.schedule_handle(key).describe.schedule.spec.intervals.map { |i| i.every.to_i }
  end
end
