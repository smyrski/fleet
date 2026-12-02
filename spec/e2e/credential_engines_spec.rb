# typed: false
# frozen_string_literal: true

require "fileutils"
require "json"
require "securerandom"
require "vault"
require "yaml"

# The database and GitHub credential engines end to end (design §10), through the scripts
# the sandbox leases them for at the call (the shell holds no credentials, ADR-0011).
#
# Database: dev Vault's database secrets engine is connected to source-db. The e2e-psql
# agent's script runs with a dynamic read-only user the sandbox leases under the run token
# (Ruby and libpq through pg, connecting with nothing but the PG* variables) and reports the
# user it ran as. When the run ends, revoking the run token revokes the lease, and Vault drops
# the user from Postgres.
#
# GitHub: the e2e-gh agent's script runs with an installation token the gateway's broker
# minted from the fake GitHub API (E2E::GithubApp), scoped to the credential's repositories
# and permissions. The script lists the repositories the token covers, checks the git
# credential helper hands git the same token, and reports the token's digest and the
# environment names it got. When the run ends, the token is revoked at GitHub.
#
# Both need FLEET_E2E_VAULT=1. AWS is exercised by spec/e2e/aws_tools_spec.rb, where dev Vault's AWS
# engine assumes roles at the fake STS for the aws tool service.
RSpec.describe "Credential engines end to end", :e2e do
  let(:suffix) { SecureRandom.hex(3) }
  let(:vault) { Vault::Client.new(address: stack.vault_url, token: "root") }

  before { skip "the sandbox leases credentials from Vault: run with FLEET_E2E_VAULT=1" unless stack.vault? }

  describe "database" do
    let(:agent_name) { "e2e-psql-#{suffix}" }

    it "runs the script as a leased read-only user and drops the user at run end" do
      configure_vault_database
      deploy_agent(agent_dir("e2e-psql", agent_name) { |agent| point_at_source_db(agent) })
      fake_llm.load(psql_script)
      reply = gateway.start_run("e2e", agent_name, { "text" => "count them" })
      expect(reply.status).to eq(202)
      run_id = reply.body.fetch("run_id")
      outcome = wait_for_workflow(reply.body.fetch("workflow_id"))
      expect(outcome["status"]).to eq("succeeded")

      select = JSON.parse(tool_results(run_id).first)
      reader = select.fetch("user")
      expect(select).to include("cmd" => "SELECT 1")
      expect(reader).to start_with("v-e2e-psql-ro-")

      # The run token's revocation revoked the lease, and Vault dropped the user.
      E2E.wait_until(timeout_ms: 30_000, message: "Vault to drop #{reader}") do
        roles_like("v-e2e-psql-%").exclude?(reader)
      end
      expect(vault.sys.policy("fleet-run-#{run_id}")).to be_nil
    end
  end

  describe "github" do
    let(:agent_name) { "e2e-gh-#{suffix}" }
    let(:fake_github) { E2E::GithubApp.app }

    it "gives the script only an installation token scoped to the credential's repos and permissions" do
      deploy_agent(agent_dir("e2e-gh", agent_name))
      fake_llm.load(gh_script)
      before = fake_github.tokens.size
      reply = gateway.start_run("e2e", agent_name, { "text" => "which repos" })
      expect(reply.status).to eq(202)
      run_id = reply.body.fetch("run_id")
      outcome = wait_for_workflow(reply.body.fetch("workflow_id"))
      expect(outcome["status"]).to eq("succeeded")

      minted = fake_github.tokens.drop(before)
      expect(minted.size).to eq(1)
      token = minted.first
      expect(token).to include("installation_id" => E2E::GithubApp::INSTALLATION_ID,
                               "repositories" => %w[api web],
                               "permissions" => { "contents" => "read", "pull_requests" => "read" })

      result = JSON.parse(tool_results(run_id).first)
      expect(result).to include("repos" => "e2e-org/api,e2e-org/web", "sha256" => token["sha256"], "git" => true)
      expect(result["env"]).to include("GH_TOKEN", "GITHUB_TOKEN", "GIT_CONFIG_COUNT")
      expect(result["env"].grep(/\A(VAULT_|AWS_|PG|FLEET_MCP|GH_ENTERPRISE)/)).to eq([])

      E2E.wait_until(timeout_ms: 30_000, message: "the run's GitHub token to be revoked") do
        fake_github.tokens.find { |t| t["seq"] == token["seq"] }["revoked"]
      end
      expect(vault.logical.list("secret/metadata/fleet/github-tokens/#{run_id}")).to eq([])
      expect(vault.sys.policy("fleet-run-#{run_id}")).to be_nil
    end
  end

  # ---- helpers

  define_method(:tool_results) do |run_id|
    transcript(run_id).select { |m| m.role == "tool" }.map(&:content)
  end

  define_method(:roles_like) do |pattern|
    source_db.exec_params("SELECT rolname FROM pg_roles WHERE rolname LIKE $1 ORDER BY rolname", [pattern])
             .map { |row| row.fetch("rolname") }
  end

  # The fixture agent copied under the stack's work dir with a fresh name.
  define_method(:agent_dir) do |fixture, name, &edit|
    dir = File.join(stack.work_dir, "credengines", name)
    FileUtils.rm_rf(dir)
    FileUtils.mkdir_p(File.dirname(dir))
    FileUtils.cp_r(File.expand_path("fixtures/credential_engines/agents/#{fixture}", __dir__), dir)
    path = File.join(dir, "agent.yaml")
    agent = YAML.safe_load_file(path)
    agent["metadata"]["name"] = name
    edit&.call(agent)
    File.write(path, YAML.dump(agent))
    dir
  end

  define_method(:point_at_source_db) do |agent|
    port = URI(stack.source_database_url).port
    agent["spec"]["credentials"].each { |c| c["target"] = "postgres://127.0.0.1:#{port}/source?sslmode=disable" }
  end

  # Dev Vault's database engine connected to source-db (over the compose network), with a
  # read-only and a read-write role on cred_e2e_items (spec/e2e/orphans_spec.rb uses the same
  # config). Users are named after their role, so the spec can tell them apart in pg_roles.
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
    grants = { "e2e-psql-ro" => ["GRANT SELECT ON cred_e2e_items TO \"{{name}}\";"],
               "e2e-psql-rw" => ["GRANT SELECT, INSERT ON cred_e2e_items TO \"{{name}}\";",
                                 "GRANT USAGE ON SEQUENCE cred_e2e_items_id_seq TO \"{{name}}\";"] }
    grants.each do |role, statements|
      vault.logical.write("database/roles/#{role}",
                          db_name: "e2e-sandbox-source", default_ttl: "5m", max_ttl: "10m",
                          creation_statements: ["CREATE ROLE \"{{name}}\" WITH LOGIN PASSWORD '{{password}}' " \
                                                "VALID UNTIL '{{expiration}}';", *statements])
    end
  end

  define_method(:psql_script) do
    { "name" => "credential-engines-psql",
      "responses" => [
        { "match" => { "contains" => "Trigger source" }, "text" => "Counting.",
          "tool_calls" => [{ "name" => "scripts__psql",
                             "arguments" => { "sql" => "select count(*) from cred_e2e_items" } }] },
        { "match" => { "tool" => "scripts__psql" }, "text" => "Counted." }
      ] }
  end

  define_method(:gh_script) do
    { "name" => "credential-engines-gh",
      "responses" => [
        { "match" => { "contains" => "Trigger source" }, "text" => "Listing.",
          "tool_calls" => [{ "name" => "scripts__gh", "arguments" => { "api" => E2E::GithubApp.url } }] },
        { "match" => { "tool" => "scripts__gh" }, "text" => "Listed." }
      ] }
  end
end
