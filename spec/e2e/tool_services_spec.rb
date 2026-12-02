# typed: false
# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "net/http"
require "securerandom"
require "vault"
require "yaml"

# Platform tool services end to end (ADR-0011, design §9.2, §10), with dev Vault
# (FLEET_E2E_VAULT=1):
#
# - The e2e-toolsvc agent calls `loki__query`. Control issued the run token and, under it,
#   the tool token, which only control and the Rails mounts can read (Fleet::ToolTokens). The
#   `loki` mount in the stack's Rails server resolves the sandbox's run-scoped bearer to the
#   run, leases the run's kv credential with the tool token and presents it to the fake Loki.
#   While the run is held, the spec checks with Vault's capabilities API that the sandbox's
#   run token cannot read that credential's path and the tool token can, that the mount
#   refuses an unknown bearer, and leases a database user with the tool token (the spec adds
#   the path to the tool policy as root, since no built tool service takes a dynamic
#   credential yet). Once the run ends, the run token's revocation has taken the tool token
#   and that lease with it, and the run's bearers no longer open the mount.
# - The shell prints the secrets it can see in its environment: none.
# - The e2e-k8sns agent's script is bound a kubernetes credential; dev Vault's kubernetes
#   engine, pointed at the stack's fake Kubernetes API, issues its token in the credential's
#   namespace.
RSpec.describe "Platform tool services end to end", :e2e do
  let(:suffix) { SecureRandom.hex(3) }
  let(:vault) { Vault::Client.new(address: stack.vault_url, token: "root") }

  before { skip "tool services lease with the run's tool token: run with FLEET_E2E_VAULT=1" unless stack.vault? }

  describe "the loki tool service" do
    let(:agent_name) { "e2e-toolsvc-#{suffix}" }
    let(:secret) { "loki-#{SecureRandom.hex(12)}" }
    let(:loki_path) { "secret/data/fleet/e2e/#{agent_name}/loki" }
    let(:gate) { "toolsvc-#{suffix}" }

    it "leases the credential server-side with the tool token, keeps it from the sandbox, and ends it with the run" do
      vault.logical.write(loki_path, data: { "token" => secret })
      configure_database
      deploy_agent(agent_dir("e2e-toolsvc", agent_name) do |agent|
        agent["spec"]["credentials"].first["path"] = "secret/fleet/e2e/#{agent_name}/loki"
      end)
      fake_llm.load(loki_script)
      seen_before = E2E::ToolServices.loki.requests.size
      reply = gateway.start_run("e2e", agent_name, { "text" => "check the logs" })
      expect(reply.status).to eq(202)
      run_id = reply.body.fetch("run_id")
      fake_llm.wait_for_requests(3) # held on the last turn, the run's tokens alive

      # (b) The mount leased the run's credential with the tool token and presented it upstream,
      # with the agent's pinned tenant; neither reached the transcript.
      calls = E2E::ToolServices.loki.requests.drop(seen_before).select { |r| r.path == "/loki/api/v1/query_range" }
      expect(calls.map { |r| [r.authorization, r.tenant] }).to eq([["Bearer #{secret}", "e2e-toolsvc"]])
      loki_result, shell_result = tool_results(run_id)
      expect(loki_result).to include("e2e loki line")
      expect(transcript(run_id).map(&:content).join).not_to include(secret)

      # (a) The sandbox's run token cannot read the tool service's credential, or the tool
      # token's record; the tool token can read the credential and nothing else of the run's.
      run_accessor = issued_accessor(run_id)
      tool = vault.logical.read("secret/data/fleet/tool-tokens/#{run_id}").data[:data]
      expect(capabilities(run_accessor, loki_path)).to eq(["deny"])
      expect(capabilities(run_accessor, "secret/data/fleet/tool-tokens/#{run_id}")).to eq(["deny"])
      expect(capabilities(tool[:accessor], loki_path)).to eq(["read"])
      expect(vault.sys.policy("fleet-mint-#{run_id}")).to be_nil # the run token can mint nothing
      expect(vault.logical.read("auth/token/roles/fleet-tool-#{run_id}")).to be_nil # nor through its role

      # (b) The mount serves a live run's bearer and refuses an unknown one.
      bearer, digest = Fleet::Registry::MountTokens.mint
      plan = store.find_agent_version(Fleet::Contracts::AgentRef.new(team: "e2e", name: agent_name)).plan
      store.mount_tokens.issue(Fleet::Registry::MountTokenRecord.new(digest: digest, run_id: run_id, plan: plan,
                                                                     created_at: Time.now.utc.iso8601))
      expect(Registry::MountToken.where(run_id: run_id, revoked_at: nil).count).to eq(2) # control's and the spec's
      expect(mount_status(bearer)).to eq(200)
      expect(mount_status("not-a-bearer")).to eq(401)

      # (d) The shell saw no credential, no Vault token and no mount bearer.
      expect(shell_result).to include("vault=none mount=none loki=none")

      # (c) A lease under the tool token, to watch it die with the run token.
      lease = lease_with_tool_token(run_id, tool[:token])
      expect(roles_like("v-e2e-toolsvc-%")).to include(lease.data[:username])

      fake_llm.open_gate(gate)
      expect(wait_for_workflow(reply.body.fetch("workflow_id"))["status"]).to eq("succeeded")

      E2E.wait_until(timeout_ms: 30_000, message: "the run's tool token to be revoked with its run token") do
        vault.auth_token.lookup_accessor(tool[:accessor])
        false
      rescue Vault::HTTPClientError
        true
      end
      E2E.wait_until(timeout_ms: 30_000, message: "Vault to drop the tool token's database user") do
        roles_like("v-e2e-toolsvc-%").exclude?(lease.data[:username])
      end
      expect(vault.logical.read("secret/data/fleet/tool-tokens/#{run_id}")).to be_nil
      %w[run tool mint].each { |kind| expect(vault.sys.policy("fleet-#{kind}-#{run_id}")).to be_nil }
      E2E.wait_until(timeout_ms: 10_000, message: "the run's mount bearers to be revoked") do
        Registry::MountToken.where(run_id: run_id, revoked_at: nil).none?
      end
      expect(mount_status(bearer)).to eq(401)
      expect(Registry::MountToken.where(digest: bearer)).to be_empty # only digests are stored
    end
  end

  # Control issues the tool token as the run token, through the run's own token role, while
  # the run's mint policy exists. A probe subclass of Control::Vault tries, with the real run
  # token at that very moment, to mint a token carrying another run's tool policy every way
  # Vault offers; Vault refuses each. Once issuing returns, the run token can mint nothing.
  describe "the minting window" do
    let(:agent_name) { "e2e-toolsvc-#{suffix}" }
    let(:attempts) { {} }

    it "never lets a run token mint a token carrying another run's tool policy" do
      vault.logical.write("secret/data/fleet/e2e/#{agent_name}/loki", data: { "token" => "x" })
      plan = deploy_agent(agent_dir("e2e-toolsvc", agent_name) do |agent|
        agent["spec"]["credentials"].first["path"] = "secret/fleet/e2e/#{agent_name}/loki"
      end).plan
      run_a = "run_mint_a_#{suffix}"
      run_b = "run_mint_b_#{suffix}"
      control = Fleet::Control::Vault.new(address: stack.vault_url, token: "root")
      control.issue_run_token(run_id: run_b, plan: plan, ttl_seconds: 300)
      # Run B mid-window as well: its role exists while run A's token tries it.
      vault.logical.write("auth/token/roles/fleet-tool-#{run_b}", **Fleet::VaultPolicy.tool_role_settings(run_b))

      token_a = probe(attempts, run_b).new(address: stack.vault_url, token: "root")
                                      .issue_run_token(run_id: run_a, plan: plan, ttl_seconds: 300)
      expect(attempts).to eq("own role, other run's policy" => :refused, "other run's role" => :refused,
                             "plain create, other run's policy" => :refused, "own role, own policy" => :allowed)
      after = Vault::Client.new(address: stack.vault_url, token: token_a.token)
      expect(outcome { after.auth_token.create_with_role("fleet-tool-#{run_a}", policies: ["fleet-tool-#{run_a}"]) })
        .to eq(:refused)
      expect(vault.sys.policy("fleet-mint-#{run_a}")).to be_nil
    ensure
      control&.revoke_run(run_id: run_b, accessor: nil)
      control&.revoke_run(run_id: run_a, accessor: token_a&.accessor)
    end
  end

  # A granted approval issues one token, bound to the run, the call id, the tool and the
  # arguments; the notion service consumes it to lease the gated write credential and files
  # the page once. The spec then drives the mount itself with tokens it issues for the run
  # the way control does: a retry of the same attempt (same idempotency key) gets the same
  # answer and no second page, a replay under another key is refused, and a token cannot
  # serve another call id, tool or argument set.
  describe "single-use approval tokens" do
    let(:agent_name) { "e2e-approvaltoken-#{suffix}" }
    let(:secrets) { { "notion-ro" => "ro-#{SecureRandom.hex(8)}", "notion-rw" => "rw-#{SecureRandom.hex(8)}" } }
    let(:gate) { "approvaltoken-#{suffix}" }
    let(:fields) do
      { "title" => "checkout OOM", "service" => "checkout", "severity" => "high", "summary" => "OOM-killed.",
        "impact" => "One replica.", "timeline" => ["13:56 OOM"], "evidence" => ["log line"],
        "actions_taken" => ["none"] }
    end

    it "runs an approved call once and refuses a replayed or misused token" do
      secrets.each do |name, value|
        vault.logical.write("secret/data/fleet/e2e/#{agent_name}/#{name}", data: { "token" => value })
      end
      record = deploy_agent(agent_dir("e2e-approvaltoken", agent_name) do |agent|
        agent["spec"]["credentials"].each { |c| c["path"] = "secret/fleet/e2e/#{agent_name}/#{c['name']}" }
      end)
      fake_llm.load(writeup_script)
      pages = E2E::ToolServices.notion.pages.size
      reply = gateway.start_run("e2e", agent_name, { "text" => "write it up" })
      expect(reply.status).to eq(202)
      run_id = reply.body.fetch("run_id")
      request = E2E.wait_until(timeout_ms: 60_000, message: "the write-up's approval request") do
        Registry::Approval.where(run_id: run_id).first
      end
      gateway.signal(run_id, "approval", { "request_id" => request.request_id, "approved" => true,
                                           "approver" => "e2e-oncall" })
      fake_llm.wait_for_requests(2) # held after the write-up

      # The approved call ran once, with the gated write credential.
      filed = E2E::ToolServices.notion.pages.drop(pages)
      expect(filed.map(&:authorization)).to eq(["Bearer #{secrets['notion-rw']}"])
      token_row = Registry::ApprovalToken.find_by(run_id: run_id)
      expect(token_row.attributes).to include("call_id" => "toolu_writeup", "tool" => "create_writeup")
      expect(token_row.consumed_at).not_to be_nil
      expect(token_row.consumed_key).to end_with(":toolu_writeup")
      kinds = audit_events(run_id).map(&:kind)
      expect(kinds).to include("approval.token_issued")

      # The mount, driven directly with tokens issued for this run as control issues them.
      bearer = mount_bearer(run_id, record.plan)
      args = { "template" => "investigation", "fields" => fields }
      token = issue_token(run_id, "toolu_spec", "create_writeup", args)
      first = writeup(bearer, token, "toolu_spec", "key-1", args)
      expect(first["isError"]).to be_falsey
      expect(E2E::ToolServices.notion.pages.size).to eq(pages + 2)
      expect(writeup(bearer, token, "toolu_spec", "key-1", args)).to eq(first) # the same attempt, retried
      expect(E2E::ToolServices.notion.pages.size).to eq(pages + 2) # no second page
      replayed = writeup(bearer, token, "toolu_spec", "key-2", args)
      expect([replayed["isError"], text_of(replayed)]).to match([true, /not valid for this call/])

      other = issue_token(run_id, "toolu_two", "create_writeup", args)
      expect(writeup(bearer, other, "toolu_three", "key-3", args)["isError"]).to be(true)  # another call id
      changed = args.merge("fields" => fields.merge("title" => "something else"))
      expect(writeup(bearer, other, "toolu_two", "key-3", changed)["isError"]).to be(true) # other arguments
      wrong_tool = issue_token(run_id, "toolu_four", "append_section", args)
      expect(writeup(bearer, wrong_tool, "toolu_four", "key-4", args)["isError"]).to be(true) # another tool
      expect(E2E::ToolServices.notion.pages.size).to eq(pages + 2)
      expect(writeup(bearer, other, "toolu_two", "key-5", args)["isError"]).to be_falsey # unspent by the misuse
      expect(E2E::ToolServices.notion.pages.size).to eq(pages + 3)

      fake_llm.open_gate(gate)
      expect(wait_for_workflow(reply.body.fetch("workflow_id"))["status"]).to eq("succeeded")
      texts = transcript(run_id).map(&:content).join + audit_events(run_id).map { |e| e.detail.to_s }.join
      expect(texts).not_to include(token, other, secrets["notion-rw"])
    end
  end

  describe "a kubernetes credential's namespace" do
    let(:agent_name) { "e2e-k8sns-#{suffix}" }

    it "asks Vault for the token in the credential's namespace, which the run policy pins" do
      configure_kubernetes
      deploy_agent(agent_dir("e2e-k8sns", agent_name))
      fake_llm.load(kube_script)
      before = E2E::ToolServices.kube.issued.size
      reply = gateway.start_run("e2e", agent_name, { "text" => "show the kubeconfig" })
      expect(reply.status).to eq(202)
      run_id = reply.body.fetch("run_id")
      fake_llm.wait_for_requests(2)
      policy = vault.sys.policy("fleet-run-#{run_id}").rules
      expect(policy).to include('path "kubernetes/creds/e2e-k8s-ro"', '"kubernetes_namespace" = ["e2e-pay"]')
      fake_llm.open_gate("k8sns-#{suffix}")
      expect(wait_for_workflow(reply.body.fetch("workflow_id"))["status"]).to eq("succeeded")

      text = tool_results(run_id).first
      expect(text).to include('"namespace":"e2e-pay"')
      issued = E2E::ToolServices.kube.issued.drop(before)
      expect(issued.pluck("namespace")).to eq(["e2e-pay"])
      result = JSON.parse(text)
      expect(result).to include("namespace" => "e2e-pay",
                                "sha256" => Digest::SHA256.hexdigest(issued.first["token"]))
      token_requests = E2E::ToolServices.kube.requests.select { |r| r.path.end_with?("/token") }
      expect(token_requests.last.path).to eq("/api/v1/namespaces/e2e-pay/serviceaccounts/fleet-e2e-reader/token")
    end
  end

  # ---- helpers

  define_method(:mount_bearer) do |run_id, plan|
    bearer, digest = Fleet::Registry::MountTokens.mint
    store.mount_tokens.issue(Fleet::Registry::MountTokenRecord.new(digest: digest, run_id: run_id, plan: plan,
                                                                   created_at: Time.now.utc.iso8601))
    bearer
  end

  # A token for `call_id` as approval.record_decision issues one (the pinned template aside).
  define_method(:issue_token) do |run_id, call_id, tool, args|
    token, digest = Fleet::Registry::ApprovalTokens.mint
    now = Time.now.utc
    store.approval_tokens.issue(Fleet::Registry::ApprovalTokenRecord.new(
                                  digest: digest, approval_id: "#{run_id}:spec:#{call_id}:#{tool}", run_id: run_id,
                                  call_id: call_id, tool: tool, issued_at: now.iso8601,
                                  expires_at: (now + 600).iso8601,
                                  args_digest: Fleet::Registry::ApprovalTokens.args_digest(args, ["template"])
                                ))
    token
  end

  # One create_writeup through the notion mount, as the sandbox sends it; the JSON-RPC result.
  define_method(:writeup) do |bearer, token, call_id, key, args|
    uri = URI("#{stack.gateway_url}/mcp/notion")
    request = Net::HTTP::Post.new(uri, "Content-Type" => "application/json",
                                       "Accept" => "application/json, text/event-stream",
                                       "Authorization" => "Bearer #{bearer}", "X-Fleet-Tool-Call" => call_id,
                                       "X-Fleet-Approval-Token" => token, "X-Fleet-Idempotency-Key" => key)
    request.body = JSON.generate(jsonrpc: "2.0", id: 1, method: "tools/call",
                                 params: { name: "create_writeup", arguments: args })
    JSON.parse(Net::HTTP.start(uri.host, uri.port) { |http| http.request(request) }.body).fetch("result")
  end

  define_method(:text_of) { |result| result.dig("content", 0, "text").to_s }

  define_method(:writeup_script) do
    { "name" => "tool-services-approval-token",
      "responses" => [
        { "match" => { "contains" => "Trigger source" }, "text" => "Filing the write-up.",
          "tool_calls" => [{ "id" => "toolu_writeup", "name" => "notion__create_writeup",
                             "arguments" => { "fields" => fields } }] },
        { "match" => { "tool" => "notion__create_writeup" }, "hold" => gate, "text" => "Filed." }
      ] }
  end

  # :allowed when the block's Vault call succeeds, :refused when Vault answers 4xx.
  define_method(:outcome) do |&block|
    block.call
    :allowed
  rescue Vault::HTTPClientError
    :refused
  end

  # Control::Vault that, with the run token in hand and its mint policy live, tries to mint
  # for `other` before issuing the tool token as usual.
  define_method(:probe) do |log, other|
    spec = self
    Class.new(Fleet::Control::Vault) do
      define_method(:issue_tool_token) do |run_id, run_token, ttl_seconds|
        as_run = Vault::Client.new(address: spec.stack.vault_url, token: run_token.token)
        role = ->(name, policy) { as_run.auth_token.create_with_role(name, policies: [policy], ttl: "60s") }
        log["own role, other run's policy"] = spec.outcome { role.call("fleet-tool-#{run_id}", "fleet-tool-#{other}") }
        log["other run's role"] = spec.outcome { role.call("fleet-tool-#{other}", "fleet-tool-#{other}") }
        log["plain create, other run's policy"] =
          spec.outcome { as_run.auth_token.create(policies: ["fleet-tool-#{other}"], ttl: "60s") }
        log["own role, own policy"] = spec.outcome { role.call("fleet-tool-#{run_id}", "fleet-tool-#{run_id}") }
        super(run_id, run_token, ttl_seconds)
      end
    end
  end

  define_method(:tool_results) do |run_id|
    transcript(run_id).select { |m| m.role == "tool" }.map(&:content)
  end

  define_method(:agent_dir) do |fixture, name, &edit|
    dir = File.join(stack.work_dir, "toolsvc", name)
    FileUtils.rm_rf(dir)
    FileUtils.mkdir_p(File.dirname(dir))
    FileUtils.cp_r(File.expand_path("fixtures/tool_services/agents/#{fixture}", __dir__), dir)
    path = File.join(dir, "agent.yaml")
    agent = YAML.safe_load_file(path)
    agent["metadata"]["name"] = name
    edit&.call(agent)
    File.write(path, YAML.dump(agent))
    dir
  end

  define_method(:issued_accessor) do |run_id|
    audit_events(run_id).find { |e| e.kind == "credential_issued" && e.detail["kind"] == "vault_run_token" }
                        .detail.fetch("accessor")
  end

  # What a token (by accessor) may do on `path`, as Vault answers it.
  define_method(:capabilities) do |accessor, path|
    answer = vault.logical.write("sys/capabilities-accessor", accessor: accessor, paths: [path])
    answer.data[path.to_sym] || answer.data[:capabilities]
  end

  define_method(:mount_status) do |bearer|
    uri = URI("#{stack.gateway_url}/mcp/loki")
    request = Net::HTTP::Post.new(uri, "Content-Type" => "application/json",
                                       "Accept" => "application/json, text/event-stream",
                                       "Authorization" => "Bearer #{bearer}")
    request.body = JSON.generate(jsonrpc: "2.0", id: 1, method: "tools/list", params: {})
    Net::HTTP.start(uri.host, uri.port) { |http| http.request(request) }.code.to_i
  end

  define_method(:roles_like) do |pattern|
    source_db.exec_params("SELECT rolname FROM pg_roles WHERE rolname LIKE $1", [pattern]).field_values("rolname")
  end

  # Dev Vault's database engine connected to source-db, with one role for the tool token.
  define_method(:configure_database) do
    begin
      vault.sys.mount("database", "database")
    rescue Vault::HTTPClientError => e
      raise unless e.message.include?("path is already in use")
    end
    vault.logical.write("database/config/e2e-toolsvc-source",
                        plugin_name: "postgresql-database-plugin", allowed_roles: "e2e-toolsvc-ro",
                        connection_url: "postgresql://{{username}}:{{password}}@source-db:5432/source?sslmode=disable",
                        username: "source", password: "source",
                        username_template: '{{ printf "v-%s-%s" .RoleName (random 8) | lowercase }}')
    vault.logical.write("database/roles/e2e-toolsvc-ro",
                        db_name: "e2e-toolsvc-source", default_ttl: "5m", max_ttl: "10m",
                        creation_statements: ["CREATE ROLE \"{{name}}\" WITH LOGIN PASSWORD '{{password}}' " \
                                              "VALID UNTIL '{{expiration}}';"])
  end

  # Adds the database role to the run's tool policy (as root) and leases a user with the tool
  # token itself: a lease that is a child of the tool token.
  define_method(:lease_with_tool_token) do |run_id, tool_token|
    name = "fleet-tool-#{run_id}"
    rules = vault.sys.policy(name).rules
    vault.sys.put_policy(name, "#{rules}path \"database/creds/e2e-toolsvc-ro\" {\n  capabilities = [\"read\"]\n}\n")
    Vault::Client.new(address: stack.vault_url, token: tool_token).logical.read("database/creds/e2e-toolsvc-ro")
  end

  # Dev Vault's kubernetes engine against the fake Kubernetes API, with a role bound to an
  # existing service account in the e2e-pay namespace.
  define_method(:configure_kubernetes) do
    begin
      vault.sys.mount("kubernetes", "kubernetes")
    rescue Vault::HTTPClientError => e
      raise unless e.message.include?("path is already in use")
    end
    vault.logical.write("kubernetes/config", kubernetes_host: E2E::ToolServices.kube_url_for_vault,
                                             service_account_jwt: "e2e-not-a-jwt", disable_local_ca_jwt: true)
    vault.logical.write("kubernetes/roles/e2e-k8s-ro", allowed_kubernetes_namespaces: ["e2e-pay"],
                                                       service_account_name: "fleet-e2e-reader",
                                                       token_default_ttl: "10m", token_max_ttl: "20m")
  end

  define_method(:loki_script) do
    shell = 'echo "vault=${VAULT_TOKEN:-none} mount=${FLEET_MCP_RUN_TOKEN:-none} loki=${LOKI_TOKEN:-none}"'
    { "name" => "tool-services-loki",
      "responses" => [
        { "match" => { "contains" => "Trigger source" }, "text" => "Reading the logs.",
          "tool_calls" => [{ "name" => "loki__query", "arguments" => { "query" => '{app="e2e"}' } }] },
        { "match" => { "tool" => "loki__query", "tool_result" => "e2e loki line" }, "text" => "Looking around.",
          "tool_calls" => [{ "name" => "shell", "arguments" => { "command" => shell } }] },
        { "match" => { "tool" => "shell", "tool_result" => "vault=" }, "hold" => gate, "text" => "Done." }
      ] }
  end

  define_method(:kube_script) do
    { "name" => "tool-services-k8sns",
      "responses" => [
        { "match" => { "contains" => "Trigger source" }, "text" => "Checking.",
          "tool_calls" => [{ "name" => "scripts__kube", "arguments" => { "probe" => "x" } }] },
        { "match" => { "tool" => "scripts__kube" }, "hold" => "k8sns-#{suffix}", "text" => "Done." }
      ] }
  end
end
