# typed: false
# frozen_string_literal: true

require "fileutils"
require "securerandom"
require "vault"
require "yaml"

# Orphan reconciliation end to end (design §8.7, §10, §12). A parent run waits on a subagent
# that leased a read-only database user from dev Vault and then hangs on its next model call
# (a fake LLM gate). The spec terminates the parent through Temporal: parent close policy
# TERMINATE terminates the child too, so neither workflow runs its cleanup. Both run rows
# stay open, the child's sandbox process keeps running, and its Vault token, its policy and
# the database user under its lease stay alive. Two reaper passes started at once then
# close both runs exactly once, stop the child's sandbox, revoke its token (a lookup of the
# accessor fails), delete its policy, and Vault drops the leased user from source-db.
#
# Needs FLEET_E2E_VAULT=1.
RSpec.describe "Orphan reconciliation end to end", :e2e do
  let(:vault) { Vault::Client.new(address: stack.vault_url, token: "root") }
  let(:gate) { "orphan-#{SecureRandom.hex(4)}" }

  before { skip "the child leases a database user from Vault: run with FLEET_E2E_VAULT=1" unless stack.vault? }

  it "closes a terminated parent and its stubborn child once, stops the child's sandbox and ends its credentials" do
    configure_vault_database
    deploy_agent(agent_dir("e2e-orphan-child"))
    deploy_agent(agent_dir("e2e-orphan-parent"))
    fake_llm.load(script)
    reply = gateway.start_run("e2e", "e2e-orphan-parent", { "text" => "PARENT-ORPHAN" })
    expect(reply.status).to eq(202)
    run_id = reply.body.fetch("run_id")
    child_id = "#{run_id}_s1"

    # The child leased its user and is now held mid-turn.
    E2E.wait_until(timeout_ms: E2E::Helpers::RUN_TIMEOUT_MS, message: "the child's held model call") do
      fake_llm.requests.any? { |r| r["hold"] == gate }
    end
    reader = tool_results(child_id).first.to_s[/"user":"([^"]+)"/, 1]
    expect(reader).to start_with("v-e2e-psql-ro-")
    expect(roles_like("v-e2e-psql-ro-%")).to include(reader)
    started = audit_events(child_id).find { |e| e.kind == "sandbox.started" }
    accessor = started.detail.fetch("vault_token_accessor")
    pid = Integer(started.detail.fetch("sandbox_id").delete_prefix("local:"))

    # An operator terminates the parent: the child is terminated with it and nothing cleans up.
    temporal.workflow_handle(reply.body.fetch("workflow_id")).terminate("e2e: parent lost")
    E2E.wait_until(timeout_ms: 30_000, message: "the child workflow to be terminated") do
      temporal.workflow_handle("subagent:#{child_id}").describe.status ==
        Temporalio::Client::WorkflowExecutionStatus::TERMINATED
    end
    expect(Fleet::Registry::Ledger::ACTIVE_STATUSES).to include(run_row(run_id).status, run_row(child_id).status)
    expect(alive?(pid)).to be(true)
    expect(vault.auth_token.lookup_accessor(accessor)).not_to be_nil

    # Two reapers racing reconcile each run once.
    results = reap(2)
    closed = results.flat_map { |r| r.fetch("closed") }
    expect(closed.count(child_id)).to eq(1)
    expect(closed.count(run_id)).to eq(1)
    expect(results.flat_map { |r| r.fetch("errors").keys }).not_to include(run_id, child_id)

    child = run_row(child_id)
    expect(child.status).to eq("failed")
    expect(child.outcome.summary).to eq("orphaned: workflow subagent:#{child_id} closed without finishing the run")
    expect(run_row(run_id).status).to eq("failed")
    orphan_audits = audit_events(child_id).select { |e| e.kind == "reaper.closed_orphan" }
    expect(orphan_audits.size).to eq(1)
    expect(orphan_audits.first.detail).to include("from_status" => "running", "workflow_status" => "terminated")
    # The pass that closed the child revoked its token; a racing pass's local sweep may log
    # a second, idempotent revocation.
    expect(audit_events(child_id).count { |e| e.kind == "credential_revoked" && e.actor == "reaper" }).to be >= 1

    # The sandbox is gone, the token revoked, the policy deleted, the leased user dropped.
    E2E.wait_until(timeout_ms: 10_000, message: "sandbox #{pid} to exit") { !alive?(pid) }
    expect { vault.auth_token.lookup_accessor(accessor) }.to raise_error(Vault::HTTPClientError)
    expect(vault.sys.policy("fleet-run-#{child_id}")).to be_nil
    E2E.wait_until(timeout_ms: 30_000, message: "Vault to drop #{reader}") do
      roles_like("v-e2e-psql-ro-%").exclude?(reader)
    end

    # The root's row and settled quota cover the child's spend, by the ledger.
    expect(run_row(run_id).spend_usd_micros).to eq(store.spend_for_run(run_id))
    expect(Registry::QuotaEntry.find_by(run_id: run_id).attributes)
      .to include("settled" => true, "amount_usd_micros" => store.spend_for_run(run_id))
  ensure
    fake_llm.open_gate(gate) if stack.vault?
  end

  # ---- helpers

  define_method(:alive?) do |pid|
    Process.kill(0, pid)
    true
  rescue Errno::ESRCH
    false
  end

  # Starts `count` reaper passes at once on the real control worker and returns their results.
  define_method(:reap) do |count|
    ids = Array.new(count) { "e2e-orphans-sweep-#{SecureRandom.hex(6)}" }
    ids.each { |id| temporal.start_workflow("ReaperWorkflow", nil, id: id, task_queue: "control") }
    ids.map { |id| wait_for_workflow(id) }
  end

  define_method(:tool_results) do |run_id|
    transcript(run_id).select { |m| m.role == "tool" }.map(&:content)
  end

  define_method(:roles_like) do |pattern|
    source_db.exec_params("SELECT rolname FROM pg_roles WHERE rolname LIKE $1 ORDER BY rolname", [pattern])
             .map { |row| row.fetch("rolname") }
  end

  # The fixture agent copied under the stack's work dir, its credential pointed at this
  # stack's source-db.
  define_method(:agent_dir) do |name|
    dir = File.join(stack.work_dir, "orphans", name)
    FileUtils.rm_rf(dir)
    FileUtils.mkdir_p(File.dirname(dir))
    FileUtils.cp_r(File.expand_path("fixtures/orphans/agents/#{name}", __dir__), dir)
    path = File.join(dir, "agent.yaml")
    agent = YAML.safe_load_file(path)
    port = URI(stack.source_database_url).port
    agent["spec"]["credentials"].each { |c| c["target"] = "postgres://127.0.0.1:#{port}/source?sslmode=disable" }
    File.write(path, YAML.dump(agent))
    dir
  end

  # Dev Vault's database engine on source-db with the read-only role, as
  # spec/e2e/credential_engines_spec.rb configures it (the same config and role, so the
  # two specs can run in either order).
  define_method(:configure_vault_database) do
    source_db.exec("CREATE TABLE IF NOT EXISTS cred_e2e_items (id serial PRIMARY KEY, note text NOT NULL)")
    begin
      vault.sys.mount("database", "database")
    rescue Vault::HTTPClientError => e
      raise unless e.message.include?("path is already in use")
    end
    vault.logical.write("database/config/e2e-sandbox-source",
                        plugin_name: "postgresql-database-plugin", allowed_roles: "e2e-psql-ro,e2e-psql-rw",
                        connection_url: "postgresql://{{username}}:{{password}}@source-db:5432/source?sslmode=disable",
                        username: "source", password: "source",
                        username_template: '{{ printf "v-%s-%s" .RoleName (random 8) | lowercase }}')
    vault.logical.write("database/roles/e2e-psql-ro",
                        db_name: "e2e-sandbox-source", default_ttl: "5m", max_ttl: "10m",
                        creation_statements: ["CREATE ROLE \"{{name}}\" WITH LOGIN PASSWORD '{{password}}' " \
                                              "VALID UNTIL '{{expiration}}';",
                                              "GRANT SELECT ON cred_e2e_items TO \"{{name}}\";"])
  end

  # The parent spawns the child and waits; the child selects through its script (as the
  # leased user), then hangs on the gate.
  define_method(:script) do
    { "name" => "orphans",
      "responses" => [
        { "match" => { "contains" => "TASK-ORPHAN", "tool" => "scripts__psql" }, "hold" => gate, "text" => "Done." },
        { "match" => { "contains" => "TASK-ORPHAN" }, "text" => "Counting.",
          "tool_calls" => [{ "name" => "scripts__psql",
                             "arguments" => { "sql" => "select count(*) from cred_e2e_items" } }] },
        { "match" => { "contains" => "PARENT-ORPHAN" }, "text" => "Delegating.",
          "tool_calls" => [{ "name" => "spawn_subagent",
                             "arguments" => { "agent" => "e2e-orphan-child", "task" => "TASK-ORPHAN: count rows",
                                              "wait" => true } }] }
      ] }
  end
end
