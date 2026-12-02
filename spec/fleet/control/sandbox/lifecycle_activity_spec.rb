# typed: false
# frozen_string_literal: true

require "fleet/control/sandbox/activities"
require "support/factories"

RSpec.describe Fleet::Control::Sandbox::LifecycleActivity do
  let(:store) { Fleet::Registry::MemoryStore.new }
  let(:config) { Fleet::Control::Config.new(sandbox_mode: "local", vault_address: "http://v", vault_token: "t") }
  let(:backend) { typed_double(Fleet::Control::Sandbox::Backend, mode: "local", stop: nil) }
  let(:vault) { typed_double(Fleet::Control::Vault, revoke_run: nil) }
  let(:token) { Fleet::Control::Vault::RunToken.new(token: "s.secret", accessor: "acc-1") }
  let(:clock) { -> { Time.utc(2026, 10, 31) } }
  let(:index) { Fleet::Control::SandboxIndex.new(store: store) }

  define_method(:components) do |vault: nil, config: self.config|
    Fleet::Control::Components.new(config: config, store: store, vault: vault,
                                   backends: { "local" => backend, "kubernetes" => backend })
  end

  define_method(:start_input) do
    Fleet::Contracts::SandboxStartInput.new(run_id: "run_1", plan: Factories.run_plan, bundle_uri: "file:///b",
                                            task_queue: "sandbox-run_1", wallclock_seconds: 300).to_h
  end

  describe Fleet::Control::Sandbox::StartActivity do
    it "is registered as sandbox.start" do
      activity = described_class.new(components: components)
      expect(Temporalio::Activity::Definition::Info.from_activity(activity).name).to eq("sandbox.start")
    end

    it "issues a token, starts the sandbox with it, indexes it, and returns only the accessor" do
      allow(vault).to receive(:issue_run_token).and_return(token)
      allow(backend).to receive(:start) do |request, &heartbeat|
        expect(request.env).to include("FLEET_RUN_ID" => "run_1", "VAULT_ADDR" => "http://v", "HTTPS_PROXY" => "http://p",
                                       "FLEET_SCRIPTS_PORT" => "0") # local sandboxes bind a free port
        expect(request.env).not_to have_key("VAULT_TOKEN")
        expect(request.env).not_to have_key("LOKI_URL") # Loki is a tool service, reached through control
        expect(request.secret_env).to eq("VAULT_TOKEN" => "s.secret")
        heartbeat.call
        "local:42"
      end
      activity = described_class.new(components: components(vault: vault), clock: clock,
                                     process_env: { "HTTPS_PROXY" => "http://p", "LOKI_URL" => "http://l" })
      out = activity.execute(start_input)
      expect(out).to eq("sandbox_id" => "local:42", "task_queue" => "sandbox-run_1", "vault_token_accessor" => "acc-1",
                        "mode" => "local")
      expect(out.to_s).not_to include("s.secret")
      expect(vault).to have_received(:issue_run_token)
        .with(run_id: "run_1", plan: having_attributes(agent: having_attributes(name: "k8s-alert-triage")),
              ttl_seconds: 900)
      expect(index.lookup("run_1").accessor).to eq("acc-1")
      expect(store.audit_for_run("run_1").map(&:kind)).to include("credential_issued", "sandbox.started")
      expect(store.audit_for_run("run_1").map(&:to_h).to_s).not_to include("s.secret")
    end

    it "heartbeats through the activity context when one exists" do
      context = instance_double(Temporalio::Activity::Context, heartbeat: nil)
      allow(Temporalio::Activity::Context).to receive(:current_or_nil).and_return(context)
      allow(backend).to receive(:start) { |_r, &hb| hb.call && "local:1" }
      described_class.new(components: components).execute(start_input)
      expect(context).to have_received(:heartbeat)
    end

    it "keeps the convention scripts port for kubernetes sandboxes" do
      k8s = Fleet::Control::Config.new(sandbox_mode: "kubernetes")
      allow(backend).to receive(:start) do |request, &_heartbeat|
        expect(request.env).not_to have_key("FLEET_SCRIPTS_PORT")
        "k8s:fleet/fleet-run-run-1"
      end
      activity = described_class.new(components: components(config: k8s), clock: clock)
      expect(activity.execute(start_input)["sandbox_id"]).to eq("k8s:fleet/fleet-run-run-1")
    end

    it "starts without Vault when it is not configured" do
      allow(backend).to receive(:start).and_return("local:7")
      out = described_class.new(components: components).execute(start_input)
      expect(out["vault_token_accessor"]).to be_nil
      expect(backend).to have_received(:start) { |request| expect(request.secret_env).to eq({}) }
    end

    it "returns the indexed sandbox on retry without starting another" do
      allow(backend).to receive(:start).and_return("local:7")
      activity = described_class.new(components: components)
      first = activity.execute(start_input)
      expect(activity.execute(start_input)).to eq(first)
      expect(backend).to have_received(:start).once
    end

    it "revokes the token when the backend fails to start" do
      allow(vault).to receive(:issue_run_token).and_return(token)
      allow(backend).to receive(:start).and_raise(Fleet::Control::Sandbox::Error, "boom")
      activity = described_class.new(components: components(vault: vault))
      expect { activity.execute(start_input) }.to raise_error(Fleet::Control::Sandbox::Error, "boom")
      expect(vault).to have_received(:revoke_run).with(run_id: "run_1", accessor: "acc-1")
      expect(index.lookup("run_1")).to be_nil
    end

    it "re-raises backend failures when there is no token to revoke" do
      allow(backend).to receive(:start).and_raise("boom")
      expect { described_class.new(components: components).execute(start_input) }.to raise_error("boom")
    end

    context "with a platform tool service in the plan" do
      let(:service_plan) do
        Factories.run_plan(mcp_servers: [Fleet::Contracts::McpServerSpec.new(name: "loki", transport: "streamable",
                                                                             service: true)])
      end
      let(:service_input) do
        Fleet::Contracts::SandboxStartInput.new(run_id: "run_1", plan: service_plan, bundle_uri: "file:///b",
                                                task_queue: "sandbox-run_1", wallclock_seconds: 300).to_h
      end

      it "mints the run's mount bearer, hands it to the sandbox as a secret, and keeps only its digest" do
        delivered = nil
        allow(backend).to receive(:start) do |request, &_heartbeat|
          delivered = request.secret_env.fetch("FLEET_MCP_RUN_TOKEN")
          expect(request.env).not_to have_key("FLEET_MCP_RUN_TOKEN")
          "local:3"
        end
        config = Fleet::Control::Config.new(sandbox_mode: "local", platform_mcp_url: "http://control/mcp")
        out = described_class.new(components: components(config: config), clock: clock).execute(service_input)
        expect(out.to_s).not_to include(delivered)
        record = store.mount_tokens.resolve(delivered)
        expect([record&.run_id, record&.digest]).to eq(["run_1", Fleet::Registry::MountTokens.digest(delivered)])
        expect(record.plan.mcp_servers.map(&:name)).to eq(["loki"])
        issued = store.audit_for_run("run_1").find { |e| e.detail["kind"] == "mcp_mount_token" }
        expect([issued&.kind, issued&.detail.to_s.include?(delivered)]).to eq(["credential_issued", false])
        expect(backend).to have_received(:start) { |r| expect(r.env["FLEET_PLATFORM_MCP_URL"]).to eq("http://control/mcp") }
      end

      it "revokes the bearer when the backend fails to start" do
        delivered = nil
        allow(backend).to receive(:start) do |request, &_heartbeat|
          delivered = request.secret_env.fetch("FLEET_MCP_RUN_TOKEN")
          raise "boom"
        end
        expect { described_class.new(components: components, clock: clock).execute(service_input) }
          .to raise_error("boom")
        expect(store.mount_tokens.resolve(delivered)).to be_nil
        revoked = store.audit_for_run("run_1").find { |e| e.kind == "credential_revoked" }
        expect(revoked&.detail).to eq("kind" => "mcp_mount_token", "count" => 1)
      end
    end

    it "refuses an unknown sandbox mode" do
      odd = Fleet::Control::Config.new(sandbox_mode: "firecracker")
      activity = described_class.new(components: Fleet::Control::Components.new(config: odd, store: store))
      expect { activity.execute(start_input) }.to raise_error(Fleet::Control::Sandbox::Error, /no sandbox backend/)
    end
  end

  describe Fleet::Control::Sandbox::StopActivity do
    let(:stop_input) do
      Fleet::Contracts::SandboxStopInput.new(run_id: "run_1", sandbox_id: "local:42", vault_token_accessor: "acc-1",
                                             mode: "local").to_h
    end

    it "is registered as sandbox.stop" do
      activity = described_class.new(components: components)
      expect(Temporalio::Activity::Definition::Info.from_activity(activity).name).to eq("sandbox.stop")
    end

    it "stops the sandbox, revokes the token, and clears the index" do
      index.record(Fleet::Control::SandboxIndex::Entry.new(run_id: "run_1", sandbox_id: "local:42", mode: "local",
                                                           task_queue: "q", accessor: "acc-1", recorded_at: "x"))
      out = described_class.new(components: components(vault: vault)).execute(stop_input)
      expect(out).to eq("run_id" => "run_1", "sandbox_id" => "local:42", "stopped" => true, "token_revoked" => true)
      expect(backend).to have_received(:stop).with(run_id: "run_1", sandbox_id: "local:42")
      expect(vault).to have_received(:revoke_run).with(run_id: "run_1", accessor: "acc-1")
      expect(index.lookup("run_1")).to be_nil
      expect(store.audit_for_run("run_1").map(&:kind)).to include("credential_revoked", "sandbox.stopped")
    end

    it "revokes the run's mount bearers and unused approval tokens with it" do
      bearer, digest = Fleet::Registry::MountTokens.mint
      store.mount_tokens.issue(Fleet::Registry::MountTokenRecord.new(digest: digest, run_id: "run_1",
                                                                     plan: Factories.run_plan, created_at: "x"))
      store.approval_tokens.issue(Factories.approval_token_record("run_1"))
      described_class.new(components: components, clock: clock).execute(stop_input)
      expect(store.mount_tokens.resolve(bearer)).to be_nil
      expect(store.audit_for_run("run_1").map(&:detail)).to include("kind" => "mcp_mount_token", "count" => 1)
      expect(store.audit_for_run("run_1").map(&:detail)).to include("kind" => "approval_token", "count" => 1)
    end

    it "skips revocation without an accessor or without Vault" do
      no_accessor = described_class.new(components: components(vault: vault))
      expect(no_accessor.execute(stop_input.merge("vault_token_accessor" => nil))["token_revoked"]).to be(false)
      expect(vault).not_to have_received(:revoke_run)
      expect(described_class.new(components: components).execute(stop_input)["token_revoked"]).to be(false)
    end
  end
end
