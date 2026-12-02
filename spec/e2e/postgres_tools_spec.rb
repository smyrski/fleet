# typed: false
# frozen_string_literal: true

require "fileutils"
require "json"
require "net/http"
require "securerandom"
require "vault"
require "yaml"

# The postgres tool service end to end (ADR-0011 §2, ADR-0012), with dev Vault
# (FLEET_E2E_VAULT=1) and the compose source-db. Dev Vault's database engine issues the
# e2e-pg agent's two per-run users: a read-only one (pg_read_all_data, pg_monitor,
# default_transaction_read_only) for reads, and an approval-gated one that may signal
# backends (pg_signal_backend, and pg_read_all_stats to see whose they are) and insert orders
# for terminate_backend and execute.
#
# The spec sets up a real lock: one session of an application role holds a row lock in an
# open transaction, a second waits on it.
#
# - Turn 1 asks for postgres__terminate_backend on the holder. The run starts untrusted and
#   the tool is destructive, so it waits for a person from that first turn. While it waits,
#   the spec drives the mount itself: `locks` shows the blocking pair, a call on another
#   target is refused, several statements in one `query` are refused, and terminate without
#   its approval token is refused. Approved, it ends the holder once, its token spent, and
#   the waiter goes through.
# - Turn 2 reads as the leased read-only user: a query, a write attempt inside `query`
#   (SELECT ... FOR UPDATE) that fails because the transaction is READ ONLY, an explain, an
#   explain with ANALYZE (refused), and describe_table.
# - Turn 3 asks for execute, which always waits for a person; approved, it inserts once as
#   the read-write user.
# - When the run ends, revoking its tokens revokes both leases, and Vault drops both users.
RSpec.describe "The postgres tool service end to end", :e2e do
  let(:suffix) { SecureRandom.hex(3) }
  let(:vault) { Vault::Client.new(address: stack.vault_url, token: "root") }
  let(:agent_name) { "e2e-pg-#{suffix}" }
  let(:port) { URI(stack.source_database_url).port }
  let(:target_key) { "127.0.0.1:#{port}/source" }
  let(:note) { "fleet-#{suffix}" }
  let(:app_url) { "postgres://e2e_pg_app:app@127.0.0.1:#{port}/source" }
  let(:holder) { PG.connect(app_url, application_name: "e2e-holder-#{suffix}") }
  let(:waiter) { PG.connect(app_url, application_name: "e2e-waiter-#{suffix}") }

  before do
    skip "the postgres service leases with the run's tool token: run with FLEET_E2E_VAULT=1" unless stack.vault?
    configure_database
  end

  after do
    [holder, waiter].each { |conn| conn.close unless conn.finished? }
  end

  it "reads read-only, gates terminate and execute from turn 1 and runs each once, keeps to its pins" do
    holder_pid, backend_start, waiting = hold_a_lock
    record = deploy_agent(agent_dir)
    fake_llm.load(script(holder_pid, backend_start))
    reply = gateway.start_run("e2e", agent_name, { "text" => "orders are stuck behind a lock" })
    expect(reply.status).to eq(202)
    run_id = reply.body.fetch("run_id")

    # terminate_backend waits for a person from turn 1, the trigger named as the untrusted input.
    terminate = next_request(run_id, [])
    trigger = "trigger: api event #{run_row(run_id).trigger_id}"
    expect([terminate.turn, terminate.call.name, terminate.tainted_by])
      .to eq([1, "postgres__terminate_backend", [trigger]])
    expect(terminate.credential).to eq("db-rw")
    expect(backend_alive?(holder_pid)).to be(true)

    # The mount itself, as the sandbox calls it, while the run waits.
    bearer = mount_bearer(run_id, record.plan)
    locks = mount_call(bearer, "locks", {})
    expect(locks.first).to be(false)
    expect(locks.last).to include("pid #{holder_pid} blocks: user=e2e_pg_app",
                                  "  pid #{waiter.backend_pid} waits for ShareLock on transactionid")
    expect(mount_call(bearer, "tables", { "target" => "127.0.0.1:#{port}/elsewhere" }))
      .to eq([true, "postgres.tables: target is pinned to #{target_key.to_json} for this agent"])
    expect(mount_call(bearer, "query", { "sql" => "select 1; delete from pg_e2e_orders", "target" => target_key }))
      .to eq([true, "postgres.query: one statement per call; multiple statements are refused"])
    unapproved = mount_call(bearer, "terminate_backend", { "pid" => holder_pid, "backend_start" => backend_start,
                                                           "target" => target_key, "schema" => "public" })
    expect(unapproved).to eq([true, "postgres.terminate_backend needs this call's approval token; none was sent"])
    expect(backend_alive?(holder_pid)).to be(true)

    approve(terminate)
    execute = next_request(run_id, [terminate.id])
    expect([execute.call.name, execute.credential]).to eq(%w[postgres__execute db-rw])

    # The holder was ended once, with the spent token, and the waiter went through.
    expect(waiting.join(30)).not_to be_nil
    expect(backend_alive?(holder_pid)).to be(false)
    expect(token_row(run_id, "terminate_backend").attributes).to include("call_id" => "toolu_term")
    expect(token_row(run_id, "terminate_backend").consumed_at).not_to be_nil

    approve(execute)
    expect(wait_for_workflow(reply.body.fetch("workflow_id"))["status"]).to eq("succeeded")
    expect(token_row(run_id, "execute").consumed_at).not_to be_nil

    results = tool_results(run_id)
    expect(results[0]).to eq("terminated pid #{holder_pid} (user e2e_pg_app, application e2e-holder-#{suffix})")
    reader = results[1].lines[1].split("\t").first
    expect(reader).to start_with("v-e2e-pg-ro-")
    expect(results[1]).to start_with("current_user\tcount\n#{reader}\t")
    expect(results[2]).to include("cannot execute SELECT FOR UPDATE in a read-only transaction (SQLSTATE 25006)")
    expect(results[3]).to include("Scan on pg_e2e_orders")
    expect(results[4]).to include("postgres.explain never runs ANALYZE")
    expect(results[5]).to start_with("public.pg_e2e_orders (table, ")
    expect(results[5]).to include("pg_e2e_orders_pkey: PRIMARY KEY (id)")
    writer = results[6].lines[2].split("\t").last.strip
    expect(results[6]).to start_with("INSERT 0 1 (1 rows affected)\nid\tcurrent_user\n")
    expect(writer).to start_with("v-e2e-pg-rw-")
    expect(source_db.exec_params("SELECT count(*) FROM pg_e2e_orders WHERE note = $1", [note]).getvalue(0, 0))
      .to eq("1")

    # Revoking the run's tokens revoked both leases, and Vault dropped both users.
    E2E.wait_until(timeout_ms: 30_000, message: "Vault to drop #{reader} and #{writer}") do
      !roles_like("v-e2e-pg-%").intersect?([reader, writer])
    end
  end

  # ---- helpers

  # An application session holding a row lock in an open transaction, and a second one
  # waiting on it: [holder pid, holder backend_start, the waiter's thread].
  define_method(:hold_a_lock) do
    holder.exec("BEGIN")
    holder.exec("UPDATE pg_e2e_orders SET note = note WHERE id = 1")
    session = waiter
    thread = Thread.new { session.exec("UPDATE pg_e2e_orders SET note = note WHERE id = 1") }
    E2E.wait_until(timeout_ms: 10_000, message: "the waiter to block") do
      source_db.exec_params("SELECT 1 FROM pg_locks WHERE pid = $1 AND NOT granted", [waiter.backend_pid]).ntuples == 1
    end
    started = source_db.exec_params("SELECT backend_start::text FROM pg_stat_activity WHERE pid = $1",
                                    [holder.backend_pid]).getvalue(0, 0)
    [holder.backend_pid, started, thread]
  end

  define_method(:backend_alive?) do |pid|
    source_db.exec_params("SELECT 1 FROM pg_stat_activity WHERE pid = $1", [pid]).ntuples == 1
  end

  define_method(:token_row) do |run_id, tool|
    Registry::ApprovalToken.find_by(run_id: run_id, tool: tool)
  end

  define_method(:next_request) do |run_id, seen|
    row = E2E.wait_until(timeout_ms: 90_000, message: "run #{run_id} to ask for approval #{seen.size + 1}") do
      Registry::Approval.where(run_id: run_id).where.not(request_id: seen).first
    end
    store.find_approval(row.request_id).request
  end

  define_method(:approve) do |request|
    reply = gateway.signal(request.run_id, "approval", { "request_id" => request.id, "approved" => true,
                                                         "approver" => "e2e-oncall" })
    expect(reply.status).to be < 300
  end

  define_method(:tool_results) do |run_id|
    transcript(run_id).select { |m| m.role == "tool" }.map(&:content)
  end

  define_method(:roles_like) do |pattern|
    source_db.exec_params("SELECT rolname FROM pg_roles WHERE rolname LIKE $1", [pattern]).column_values(0)
  end

  define_method(:mount_bearer) do |run_id, plan|
    bearer, digest = Fleet::Registry::MountTokens.mint
    store.mount_tokens.issue(Fleet::Registry::MountTokenRecord.new(digest: digest, run_id: run_id, plan: plan,
                                                                   created_at: Time.now.utc.iso8601))
    bearer
  end

  # One tools/call through the postgres mount, with the sandbox's X-Fleet-* headers;
  # [isError, text]. Pinned arguments are sent as the sandbox injects them.
  define_method(:mount_call) do |bearer, tool, args|
    uri = URI("#{stack.gateway_url}/mcp/postgres")
    headers = { "Content-Type" => "application/json", "Accept" => "application/json, text/event-stream",
                "Authorization" => "Bearer #{bearer}", "X-Fleet-Tool-Call" => "toolu_spec",
                "X-Fleet-Idempotency-Key" => "spec-key" }
    request = Net::HTTP::Post.new(uri, headers)
    arguments = { "target" => target_key, "schema" => "public" }.merge(args)
    request.body = JSON.generate(jsonrpc: "2.0", id: 1, method: "tools/call",
                                 params: { name: tool, arguments: arguments })
    result = JSON.parse(Net::HTTP.start(uri.host, uri.port) { |http| http.request(request) }.body).fetch("result")
    [result["isError"] == true, result.dig("content", 0, "text").to_s]
  end

  # The fixture agent with a fresh name, its credentials and target pin at source-db's port.
  define_method(:agent_dir) do
    dir = File.join(stack.work_dir, "postgres", agent_name)
    FileUtils.rm_rf(dir)
    FileUtils.mkdir_p(File.dirname(dir))
    FileUtils.cp_r(File.expand_path("fixtures/tool_services/agents/e2e-pg", __dir__), dir)
    path = File.join(dir, "agent.yaml")
    agent = YAML.safe_load_file(path)
    File.write(path, YAML.dump(point_at_source_db(agent)))
    dir
  end

  define_method(:point_at_source_db) do |agent|
    agent["metadata"]["name"] = agent_name
    agent["spec"]["credentials"].each { |c| c["target"] = "postgres://127.0.0.1:#{port}/source?sslmode=disable" }
    agent["spec"]["tools"]["mcp"].first["constraints"]["*"]["target"] = target_key
    agent
  end

  # The orders table, the application role whose sessions hold and wait on the lock, and dev
  # Vault's database engine connected to source-db with the two roles docs/author-guide.md
  # recommends: read-only (pg_read_all_data, pg_monitor, read-only by default) and one that
  # may signal backends and insert orders.
  define_method(:configure_database) do
    create_orders
    configure_vault_database
  end

  define_method(:create_orders) do
    source_db.exec(<<~SQL.squish)
      CREATE TABLE IF NOT EXISTS pg_e2e_orders (id serial PRIMARY KEY, note text NOT NULL);
      INSERT INTO pg_e2e_orders (id, note) VALUES (1, 'first') ON CONFLICT (id) DO NOTHING;
      SELECT setval('pg_e2e_orders_id_seq', greatest((SELECT max(id) FROM pg_e2e_orders), 1));
      DO $$ BEGIN
        IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'e2e_pg_app') THEN
          CREATE ROLE e2e_pg_app LOGIN PASSWORD 'app';
        END IF;
      END $$;
      GRANT SELECT, UPDATE ON pg_e2e_orders TO e2e_pg_app;
    SQL
  end

  define_method(:configure_vault_database) do
    begin
      vault.sys.mount("database", "database")
    rescue Vault::HTTPClientError => e
      raise unless e.message.include?("path is already in use")
    end
    vault.logical.write("database/config/e2e-pg-source",
                        plugin_name: "postgresql-database-plugin", allowed_roles: "e2e-pg-ro,e2e-pg-rw",
                        connection_url: "postgresql://{{username}}:{{password}}@source-db:5432/source?sslmode=disable",
                        username: "source", password: "source",
                        username_template: '{{ printf "v-%s-%s" .RoleName (random 8) | lowercase }}')
    create = "CREATE ROLE \"{{name}}\" WITH LOGIN PASSWORD '{{password}}' VALID UNTIL '{{expiration}}';"
    grants = { "e2e-pg-ro" => ["GRANT pg_read_all_data TO \"{{name}}\";", "GRANT pg_monitor TO \"{{name}}\";",
                               "ALTER ROLE \"{{name}}\" SET default_transaction_read_only = on;"],
               "e2e-pg-rw" => ["GRANT SELECT, INSERT ON pg_e2e_orders TO \"{{name}}\";",
                               "GRANT USAGE ON SEQUENCE pg_e2e_orders_id_seq TO \"{{name}}\";",
                               "GRANT pg_signal_backend TO \"{{name}}\";",
                               "GRANT pg_read_all_stats TO \"{{name}}\";"] }
    grants.each do |role, statements|
      vault.logical.write("database/roles/#{role}", db_name: "e2e-pg-source", default_ttl: "5m", max_ttl: "10m",
                                                    creation_statements: [create, *statements])
    end
  end

  define_method(:script) do |pid, backend_start|
    { "name" => "postgres-tools",
      "responses" => [
        { "match" => { "contains" => "Trigger source" }, "text" => "Ending the session that holds the lock.",
          "tool_calls" => [{ "id" => "toolu_term", "name" => "postgres__terminate_backend",
                             "arguments" => { "pid" => pid, "backend_start" => backend_start } }] },
        { "match" => { "tool" => "postgres__terminate_backend" }, "text" => "Reading the database.",
          "tool_calls" => [
            { "name" => "postgres__query",
              "arguments" => { "sql" => "select current_user, count(*) from pg_e2e_orders" } },
            { "name" => "postgres__query", "arguments" => { "sql" => "select * from pg_e2e_orders for update" } },
            { "name" => "postgres__explain",
              "arguments" => { "sql" => "select * from pg_e2e_orders where note = 'x'" } },
            { "name" => "postgres__explain", "arguments" => { "sql" => "EXPLAIN ANALYZE select 1" } },
            { "name" => "postgres__describe_table", "arguments" => { "table" => "pg_e2e_orders" } }
          ] },
        { "match" => { "tool" => "postgres__describe_table" }, "text" => "Recording the fix.",
          "tool_calls" => [{ "id" => "toolu_exec", "name" => "postgres__execute",
                             "arguments" => { "sql" => "insert into pg_e2e_orders (note) values ('#{note}') " \
                                                       "returning id, current_user" } }] },
        { "match" => { "tool" => "postgres__execute" }, "text" => "Lock cleared and recorded." }
      ] }
  end
end
