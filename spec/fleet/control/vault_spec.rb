# typed: false
# frozen_string_literal: true

require "json"
require "fleet/control/vault"
require "support/factories"

RSpec.describe Fleet::Control::Vault do
  subject(:vault) { described_class.new(address: "http://vault.test:8200", token: "s.root") }

  let(:base) { "http://vault.test:8200/v1" }
  let(:json) { { "Content-Type" => "application/json" } }

  define_method(:auth_reply) do |token, accessor|
    { status: 200, headers: json, body: { auth: { client_token: token, accessor: accessor } }.to_json }
  end

  # Every revoke_run deletes three policies, the run's tool role and the tool token record;
  # "already gone" is fine.
  before do
    stub_request(:delete, "#{base}/auth/token/roles/fleet-tool-run_1").to_return(status: 204)
    %w[fleet-run-run_1 fleet-tool-run_1 fleet-mint-run_1].each do |policy|
      stub_request(:delete, "#{base}/sys/policy/#{policy}").to_return(status: 204)
    end
    stub_request(:delete, "#{base}/secret/metadata/fleet/tool-tokens/run_1").to_return(status: 204)
  end

  describe "#issue_run_token" do
    let(:plan) { Factories.run_plan(credentials: []) }
    let(:policy_url) { "#{base}/sys/policy/fleet-run-run_1" }

    it "writes the run's generated policy and creates a run token bound to it alone" do
      policy = stub_request(:put, policy_url).with(headers: { "X-Vault-Token" => "s.root" }).to_return(status: 204)
      stub = stub_request(:post, "#{base}/auth/token/create").with(headers: { "X-Vault-Token" => "s.root" })
                                                             .to_return(auth_reply("s.child", "acc-1"))
      token = vault.issue_run_token(run_id: "run_1", plan: plan, ttl_seconds: 3600)
      expect(token.token).to eq("s.child")
      expect(token.accessor).to eq("acc-1")
      expect(policy.with { |req| JSON.parse(req.body)["rules"] == Fleet::VaultPolicy.render(plan) })
        .to have_been_requested
      expect(stub.with do |req|
        body = JSON.parse(req.body)
        body["policies"] == ["fleet-run-run_1"] && body["ttl"] == "3600s" && body["no_default_policy"] == true &&
          body["renewable"] == false && body["meta"] == { "run_id" => "run_1", "team" => "payments",
                                                          "agent" => "k8s-alert-triage" }
      end).to have_been_requested
      expect(a_request(:put, "#{base}/sys/policy/fleet-tool-run_1")).not_to have_been_made
    end

    context "when a platform tool service is bound a credential" do
      let(:plan) do
        Factories.run_plan(
          credentials: [Fleet::Contracts::CredentialSpec.new(name: "loki", engine: "kv", path: "secret/loki/pay")],
          mcp_servers: [Fleet::Contracts::McpServerSpec.new(name: "loki", transport: "streamable", service: true,
                                                            credentials: ["loki"])]
        )
      end
      let!(:policies) do
        %w[fleet-run-run_1 fleet-tool-run_1 fleet-mint-run_1].to_h do |name|
          [name, stub_request(:put, "#{base}/sys/policy/#{name}").to_return(status: 204)]
        end
      end
      let!(:role) { stub_request(:put, "#{base}/auth/token/roles/fleet-tool-run_1").to_return(status: 204) }
      let!(:run_token) { stub_request(:post, "#{base}/auth/token/create").to_return(auth_reply("s.run", "acc-run")) }
      let!(:mint) do
        stub_request(:post, "#{base}/auth/token/create/fleet-tool-run_1").with(headers: { "X-Vault-Token" => "s.run" })
                                                                         .to_return(auth_reply("s.tool", "acc-tool"))
      end
      let!(:record) { stub_request(:put, "#{base}/secret/data/fleet/tool-tokens/run_1").to_return(status: 204) }

      it "issues the tool token as the run token's child, records it, and deletes the mint policy" do
        token = vault.issue_run_token(run_id: "run_1", plan: plan, ttl_seconds: 600)
        expect(token.token).to eq("s.run")
        expect(policies["fleet-tool-run_1"].with do |r|
          JSON.parse(r.body)["rules"] == Fleet::VaultPolicy.render_tool(plan)
        end)
          .to have_been_requested
        expect(policies["fleet-mint-run_1"]).to have_been_requested
        expect(role.with do |r|
          JSON.parse(r.body) == { "allowed_policies" => ["fleet-tool-run_1"], "orphan" => false, "renewable" => false,
                                  "token_no_default_policy" => true, "token_type" => "service" }
        end).to have_been_requested
        expect(run_token.with { |r| JSON.parse(r.body)["policies"] == %w[fleet-run-run_1 fleet-mint-run_1] })
          .to have_been_requested
        expect(mint.with do |r|
          body = JSON.parse(r.body)
          body["policies"] == ["fleet-tool-run_1"] && body["ttl"] == "600s" && body["no_default_policy"] == true
        end).to have_been_requested
        expect(record.with(body: { data: { token: "s.tool", accessor: "acc-tool" } }.to_json)).to have_been_requested
        expect(a_request(:delete, "#{base}/sys/policy/fleet-mint-run_1")).to have_been_made.once
        expect(a_request(:delete, "#{base}/sys/policy/fleet-run-run_1")).not_to have_been_made
      end

      it "writes a role for the run alone, and deletes it with the mint policy once the tool token exists" do
        vault.issue_run_token(run_id: "run_1", plan: plan, ttl_seconds: 600)
        expect(role).to have_been_requested.once
        expect(a_request(:delete, "#{base}/auth/token/roles/fleet-tool-run_1")).to have_been_made.once
        expect(policies["fleet-mint-run_1"].with do |r|
          JSON.parse(r.body)["rules"].include?("create/fleet-tool-run_1")
        end)
          .to have_been_requested
      end

      it "revokes the run token and removes everything when the tool token cannot be issued" do
        stub_request(:post, "#{base}/auth/token/create/fleet-tool-run_1").to_return(status: 200, headers: json,
                                                                                    body: { data: nil }.to_json)
        revoke = stub_request(:put, "#{base}/auth/token/revoke-accessor").with(body: { accessor: "acc-run" }.to_json)
                                                                         .to_return(status: 204)
        expect { vault.issue_run_token(run_id: "run_1", plan: plan, ttl_seconds: 600) }
          .to raise_error(described_class::Error, /no auth block for run run_1's tool token/)
        expect(revoke).to have_been_requested
        expect(a_request(:delete, "#{base}/sys/policy/fleet-tool-run_1")).to have_been_made
        expect(a_request(:delete, "#{base}/secret/metadata/fleet/tool-tokens/run_1")).to have_been_made
      end

      it "removes the policies it wrote when a policy write fails" do
        stub_request(:put, "#{base}/sys/policy/fleet-mint-run_1").to_return(status: 403, body: "denied")
        expect { vault.issue_run_token(run_id: "run_1", plan: plan, ttl_seconds: 600) }
          .to raise_error(Vault::HTTPClientError)
        expect(a_request(:delete, "#{base}/sys/policy/fleet-run-run_1")).to have_been_made
        expect(run_token).not_to have_been_requested
      end
    end

    it "reopens the run's GitHub token records, so a retried start can mint again" do
      records = instance_double(Fleet::GithubApp::TokenRecords, reopen: nil)
      stub_request(:put, policy_url).to_return(status: 204)
      stub_request(:post, "#{base}/auth/token/create").to_return(auth_reply("s.child", "acc-1"))
      described_class.new(address: "http://vault.test:8200", token: "s.root", github: records)
                     .issue_run_token(run_id: "run_1", plan: plan, ttl_seconds: 3600)
      expect(records).to have_received(:reopen).with("run_1")
    end

    it "never prints the token value" do
      token = described_class::RunToken.new(token: "s.secret", accessor: "acc")
      expect(token.inspect).to include("acc").and include("[REDACTED]")
      expect(token.to_s).not_to include("s.secret")
    end

    it "raises when Vault returns no auth block, and deletes the policy it wrote" do
      stub_request(:put, policy_url).to_return(status: 204)
      stub_request(:post, "#{base}/auth/token/create")
        .to_return(status: 200, headers: json, body: { data: nil }.to_json)
      expect { vault.issue_run_token(run_id: "run_1", plan: plan, ttl_seconds: 10) }
        .to raise_error(described_class::Error, /no auth block/)
      expect(a_request(:delete, policy_url)).to have_been_made
    end
  end

  describe "#revoke_run" do
    let(:url) { "#{base}/auth/token/revoke-accessor" }
    let(:policy_url) { "#{base}/sys/policy/fleet-run-run_1" }

    it "revokes by accessor and deletes the run's policies and tool token record" do
      stub = stub_request(:put, url).with(body: { accessor: "acc-1" }.to_json).to_return(status: 204)
      vault.revoke_run(run_id: "run_1", accessor: "acc-1")
      expect(stub).to have_been_requested
      %w[fleet-run-run_1 fleet-tool-run_1 fleet-mint-run_1].each do |policy|
        expect(a_request(:delete, "#{base}/sys/policy/#{policy}")).to have_been_made
      end
      expect(a_request(:delete, "#{base}/secret/metadata/fleet/tool-tokens/run_1")).to have_been_made
    end

    it "treats an unknown accessor, a 404 and a missing policy as already gone" do
      stub_request(:delete, policy_url).to_return(status: 404, body: "")
      stub_request(:put, url).to_return(status: 400, headers: json, body: { errors: ["invalid accessor"] }.to_json)
      expect { vault.revoke_run(run_id: "run_1", accessor: "gone") }.not_to raise_error
      stub_request(:put, url).to_return(status: 404, body: "")
      expect { vault.revoke_run(run_id: "run_1", accessor: "gone") }.not_to raise_error
    end

    it "raises other client errors" do
      stub_request(:put, url).to_return(status: 400, headers: json, body: { errors: ["bad request"] }.to_json)
      expect { vault.revoke_run(run_id: "run_1", accessor: "acc") }.to raise_error(Vault::HTTPClientError)
      stub_request(:put, url).to_return(status: 403, body: "permission denied")
      expect { vault.revoke_run(run_id: "run_1", accessor: "acc") }.to raise_error(Vault::HTTPClientError)
      stub_request(:delete, policy_url).to_return(status: 403, body: "permission denied")
      expect { vault.revoke_run(run_id: "run_1", accessor: nil) }.to raise_error(Vault::HTTPClientError)
    end

    it "revokes the GitHub tokens the broker minted for the run, and uses the tool token records it is given" do
      records = instance_double(Fleet::GithubApp::TokenRecords, revoke_run: 1)
      tool_tokens = Fleet::ToolTokens.new(vault: Vault::Client.new(address: "http://vault.test:8200", token: "s.root"),
                                          path: "kv/fleet/tools")
      record = stub_request(:delete, "#{base}/kv/metadata/fleet/tools/run_1").to_return(status: 204)
      described_class.new(address: "http://vault.test:8200", token: "s.root", github: records,
                          tool_tokens: tool_tokens).revoke_run(run_id: "run_1", accessor: nil)
      expect(records).to have_received(:revoke_run).with("run_1")
      expect(record).to have_been_requested
    end
  end

  describe "#lease_database" do
    let(:url) { "http://vault.test:8200/v1/database/creds/payments-ro" }

    it "reads a dynamic user under the control token and never prints the password" do
      stub_request(:get, url).with(headers: { "X-Vault-Token" => "s.root" })
                             .to_return(status: 200, headers: { "Content-Type" => "application/json" },
                                        body: { lease_id: "database/creds/payments-ro/l1",
                                                data: { username: "v-ro-1", password: "pw-secret" } }.to_json)
      lease = vault.lease_database(role: "payments-ro")
      expect([lease.username, lease.password, lease.lease_id]).to eq(["v-ro-1", "pw-secret",
                                                                      "database/creds/payments-ro/l1"])
      expect(lease.inspect).to include("v-ro-1", "[REDACTED]")
      expect(lease.to_s).not_to include("pw-secret")
    end

    it "raises without credentials, without a username, or on an HTTP error, never echoing the body" do
      stub_request(:get, url).to_return(status: 404, body: "")
      expect { vault.lease_database(role: "payments-ro") }.to raise_error(described_class::Error, /no database cred/)
      stub_request(:get, url).to_return(status: 200, headers: { "Content-Type" => "application/json" },
                                        body: { data: { password: "pw" } }.to_json)
      expect { vault.lease_database(role: "payments-ro") }.to raise_error(described_class::Error, /no username/)
      stub_request(:get, url).to_return(status: 403, body: "permission denied for pw-secret")
      expect { vault.lease_database(role: "payments-ro") }
        .to raise_error(described_class::Error, "Vault database lease for role payments-ro failed with HTTP 403")
    end
  end

  describe "#revoke_lease" do
    let(:url) { "http://vault.test:8200/v1/sys/revoke/database/creds/payments-ro/l1" }

    it "revokes the lease and treats an unknown lease as already revoked" do
      stub = stub_request(:put, url).to_return(status: 204)
      expect(vault.revoke_lease(lease_id: "database/creds/payments-ro/l1")).to be(true)
      expect(stub).to have_been_requested
      stub_request(:put, url).to_return(status: 404, body: "")
      expect(vault.revoke_lease(lease_id: "database/creds/payments-ro/l1")).to be(true)
      stub_request(:put, url).to_return(status: 403, body: "denied")
      expect { vault.revoke_lease(lease_id: "database/creds/payments-ro/l1") }
        .to raise_error(Vault::HTTPClientError)
    end
  end

  describe "#health" do
    it "reports the health status" do
      stub_request(:get, "http://vault.test:8200/v1/sys/health")
        .with(query: { sealedcode: "200", uninitcode: "200", standbycode: "200" })
        .to_return(status: 200, headers: { "Content-Type" => "application/json" },
                   body: { initialized: true, sealed: false, standby: false, version: "1.17.0" }.to_json)
      expect(vault.health).to eq("initialized" => true, "sealed" => false, "standby" => false, "version" => "1.17.0")
    end
  end

  it "accepts an injected client" do
    client = Vault::Client.new(address: "http://other:8200", token: "t")
    stub = stub_request(:delete, %r{\Ahttp://other:8200/v1/(sys/policy/fleet-\w+-r|secret/metadata/fleet/tool-tokens/r|auth/token/roles/fleet-tool-r)\z})
           .to_return(status: 204)
    described_class.new(address: "x", token: "y", client: client).revoke_run(run_id: "r", accessor: nil)
    expect(stub).to have_been_requested.times(5)
  end
end
