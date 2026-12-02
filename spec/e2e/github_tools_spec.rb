# typed: false
# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "net/http"
require "securerandom"
require "vault"
require "yaml"

# The github tool service end to end (ADR-0011 §2, ADR-0012), with dev Vault
# (FLEET_E2E_VAULT=1). The stack's Rails server mints the e2e-ghtools agent's installation
# tokens through the GitHub App broker from the fake GitHub API (E2E::GithubApp), which opens
# its repositories (spec/support/fake_github_api.rb) only to live tokens, within their
# repositories and permissions.
#
# - Turn 1 asks for github__comment. The run starts untrusted and the write needs trusted
#   data, so it waits for a person from that first turn. Approved, it runs once with the
#   approval-gated write credential's token, its approval token spent.
# - Turn 2 reads a pull request, a file and the issues with a read-only token (gh-ro declares
#   contents: write; a read call's token is narrowed to read), and calls the allowlisted
#   `request` for a branch; a `request` for a pull request is refused.
# - While the run is held, the spec drives the mount itself: a repository outside the pin is
#   refused, the comment without its approval token is refused, and `request` outside the
#   allowlist is refused again.
# - When the run ends, both tokens are revoked at GitHub and their records deleted.
RSpec.describe "The github tool service end to end", :e2e do
  let(:suffix) { SecureRandom.hex(3) }
  let(:vault) { Vault::Client.new(address: stack.vault_url, token: "root") }
  let(:agent_name) { "e2e-ghtools-#{suffix}" }
  let(:gate) { "ghtools-#{suffix}" }
  let(:github) { E2E::GithubApp }
  let(:repo) { "e2e-org/payments-api" }

  before do
    skip "the github service mints with the broker, which needs Vault: run with FLEET_E2E_VAULT=1" unless stack.vault?
    github.reset_api
  end

  it "reads with a read-only token, gates the comment from turn 1 and posts it once, keeps to its pins, " \
     "and revokes its tokens at teardown" do
    record = deploy_agent(agent_dir)
    fake_llm.load(script)
    minted_before = github.app.tokens.size
    reply = gateway.start_run("e2e", agent_name, { "text" => "checkout is failing after the deploy" })
    expect(reply.status).to eq(202)
    run_id = reply.body.fetch("run_id")

    # The comment waits for a person from turn 1, the trigger named as the untrusted input,
    # before anything reached GitHub.
    request = waiting_request(run_id)
    trigger = "trigger: api event #{run_row(run_id).trigger_id}"
    expect([request.call.name, request.tainted_by, request.credential]).to eq(["github__comment", [trigger], "gh-rw"])
    expect(github.api.requests).to be_empty
    approve(request)
    fake_llm.wait_for_requests(3) # held after the reads

    # Two tokens: the write credential's as declared, the read credential's narrowed to read.
    tokens = github.app.tokens.drop(minted_before)
    write = tokens.find { |t| t["permissions"] == { "issues" => "write", "pull_requests" => "write" } }
    read = tokens.find do |t|
      t["permissions"] == { "contents" => "read", "pull_requests" => "read", "issues" => "read" }
    end
    expect([tokens.size, write["repositories"],
            read["repositories"]]).to eq([2, ["payments-api"], %w[payments-api web]])

    # The comment ran once, with the write token, marked with the run and call, and spent its
    # approval token.
    writes = github.api.writes
    expect(writes.map { |w| [w.verb, w.path, token_of(w.authorization)] })
      .to eq([["POST", "/repos/e2e-org/payments-api/issues/7/comments", write["sha256"]]])
    expect(JSON.parse(writes.first.body)["body"])
      .to eq("Rolled back checkout; investigating.\n\n<!-- fleet:#{run_id}/toolu_comment -->")
    token_row = Registry::ApprovalToken.find_by(run_id: run_id)
    expect(token_row.attributes).to include("call_id" => "toolu_comment", "tool" => "comment")
    expect(token_row.consumed_at).not_to be_nil

    # Every read used the read-only token; the comment's own lookup used the write token.
    reads = github.api.requests.select { |r| r.verb == "GET" && !r.path.end_with?("/issues/7/comments") }
    expect(reads.map(&:path)).to include("/repos/e2e-org/payments-api/pulls/42",
                                         "/repos/e2e-org/payments-api/contents/config/pool.yml",
                                         "/repos/e2e-org/payments-api/branches/main")
    expect(reads.map { |r| token_of(r.authorization) }.uniq).to eq([read["sha256"]])
    results = tool_results(run_id)
    expect(results[0]).to include("commented on #7")
    expect(results[1]).to include("#42 Raise checkout DB pool to 20", "--- untrusted pull request description")
    expect(results[2]).to include("--- untrusted file config/pool.yml", "pool: 5")
    expect(results[3]).to include("#7\topen\terin\tbug")
    expect(results[4]).to include("GET branches/main", '"protected":true')
    expect(results[5]).to include("github.request: GET pulls/42 is not in this agent's allowlist")
    texts = transcript(run_id).map(&:content).join + audit_events(run_id).map { |e| e.detail.to_s }.join
    expect(texts).not_to include("ghs_fake")

    # The mount itself, as the sandbox calls it.
    bearer = mount_bearer(run_id, record.plan)
    elsewhere = mount_call(bearer, "get_pr", { "repo" => "e2e-org/web", "number" => 1 })
    expect(elsewhere).to eq([true, 'github.get_pr: repo is pinned to "e2e-org/payments-api" for this agent'])
    replayed = mount_call(bearer, "comment", { "repo" => repo, "number" => 7, "body" => "again" },
                          call: { "X-Fleet-Tool-Call" => "toolu_comment", "X-Fleet-Approval-Token" => "not-the-token",
                                  "X-Fleet-Idempotency-Key" => "replay-1" })
    expect(replayed.first).to be(true)
    expect(replayed.last).to include("not valid for this call")
    pulls = mount_call(bearer, "request", { "repo" => repo, "method" => "GET", "path" => "pulls/42",
                                            "allow" => { "branches/*" => ["GET"] } })
    expect(pulls).to eq([true, "github.request: GET pulls/42 is not in this agent's allowlist (branches/*: GET)"])
    expect(github.api.writes.size).to eq(1)

    # Teardown revokes both tokens at GitHub and deletes their records.
    expect(vault.logical.list("secret/metadata/fleet/github-tokens/#{run_id}")).to contain_exactly("gh-ro.read",
                                                                                                   "gh-rw")
    fake_llm.open_gate(gate)
    expect(wait_for_workflow(reply.body.fetch("workflow_id"))["status"]).to eq("succeeded")
    # No token minted during the run is live afterwards, and the run's records are swept,
    # leaving only the marker that refuses any late mint (TokenRecords).
    E2E.wait_until(timeout_ms: 30_000, message: "every GitHub token of the run to be revoked") do
      github.app.tokens.drop(minted_before).all? { |t| t["revoked"] }
    end
    expect(github.app.tokens.drop(minted_before).pluck("seq")).to include(read["seq"], write["seq"])
    expect(vault.logical.list("secret/metadata/fleet/github-tokens/#{run_id}")).to eq([])
    expect(vault.logical.read("secret/data/fleet/github-tokens/#{run_id}")).not_to be_nil
  end

  # ---- helpers

  define_method(:token_of) { |authorization| Digest::SHA256.hexdigest(authorization.to_s.sub(/\A(?:token|Bearer) /, "")) }

  define_method(:waiting_request) do |run_id|
    E2E.wait_until(timeout_ms: 90_000, message: "run #{run_id} waiting for approval") do
      run_row(run_id)&.status == "waiting_approval"
    end
    store.find_approval(Registry::Approval.where(run_id: run_id).sole.request_id).request
  end

  define_method(:approve) do |request|
    reply = gateway.signal(request.run_id, "approval", { "request_id" => request.id, "approved" => true,
                                                         "approver" => "e2e-oncall" })
    expect(reply.status).to be < 300
  end

  define_method(:tool_results) do |run_id|
    transcript(run_id).select { |m| m.role == "tool" }.map(&:content)
  end

  define_method(:mount_bearer) do |run_id, plan|
    bearer, digest = Fleet::Registry::MountTokens.mint
    store.mount_tokens.issue(Fleet::Registry::MountTokenRecord.new(digest: digest, run_id: run_id, plan: plan,
                                                                   created_at: Time.now.utc.iso8601))
    bearer
  end

  # One tools/call through the github mount, with the sandbox's X-Fleet-* headers in `call`;
  # [isError, text].
  define_method(:mount_call) do |bearer, tool, args, call: {}|
    uri = URI("#{stack.gateway_url}/mcp/github")
    headers = { "Content-Type" => "application/json", "Accept" => "application/json, text/event-stream",
                "Authorization" => "Bearer #{bearer}", "X-Fleet-Tool-Call" => "toolu_spec",
                "X-Fleet-Idempotency-Key" => "spec-key" }.merge(call)
    request = Net::HTTP::Post.new(uri, headers)
    request.body = JSON.generate(jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: tool, arguments: args })
    result = JSON.parse(Net::HTTP.start(uri.host, uri.port) { |http| http.request(request) }.body).fetch("result")
    [result["isError"] == true, result.dig("content", 0, "text").to_s]
  end

  define_method(:agent_dir) do
    dir = File.join(stack.work_dir, "ghtools", agent_name)
    FileUtils.rm_rf(dir)
    FileUtils.mkdir_p(File.dirname(dir))
    FileUtils.cp_r(File.expand_path("fixtures/tool_services/agents/e2e-ghtools", __dir__), dir)
    path = File.join(dir, "agent.yaml")
    agent = YAML.safe_load_file(path)
    agent["metadata"]["name"] = agent_name
    File.write(path, YAML.dump(agent))
    dir
  end

  define_method(:script) do
    { "name" => "github-tools",
      "responses" => [
        { "match" => { "contains" => "Trigger source" }, "text" => "Telling the issue first.",
          "tool_calls" => [{ "id" => "toolu_comment", "name" => "github__comment",
                             "arguments" => { "number" => 7, "body" => "Rolled back checkout; investigating." } }] },
        { "match" => { "tool" => "github__comment" }, "text" => "Reading the change.",
          "tool_calls" => [
            { "name" => "github__get_pr", "arguments" => { "number" => 42 } },
            { "name" => "github__get_file", "arguments" => { "path" => "config/pool.yml" } },
            { "name" => "github__list_issues", "arguments" => {} },
            { "name" => "github__request", "arguments" => { "method" => "GET", "path" => "branches/main" } },
            { "name" => "github__request", "arguments" => { "method" => "GET", "path" => "pulls/42" } }
          ] },
        { "match" => { "tool" => "github__request" }, "hold" => gate, "text" => "Commented and checked." }
      ] }
  end
end
