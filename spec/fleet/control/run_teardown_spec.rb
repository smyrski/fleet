# typed: false
# frozen_string_literal: true

require "fleet/control/run_teardown"
require "support/factories"

RSpec.describe Fleet::Control::RunTeardown do
  subject(:teardown) { described_class.new(store: store, backends: backends, vault: vault, clock: clock) }

  let(:store) { Fleet::Registry::MemoryStore.new }
  let(:backend) { typed_double(Fleet::Control::Sandbox::Backend, mode: "local", stop: nil) }
  let(:backends) { { "local" => backend } }
  let(:vault) { typed_double(Fleet::Control::Vault, revoke_run: nil) }
  let(:clock) { -> { Time.utc(2026, 11, 9, 12) } }
  let(:index) { Fleet::Control::SandboxIndex.new(store: store) }

  define_method(:indexed) do |id, mode: "local", accessor: "acc-#{id}"|
    index.record(Fleet::Control::SandboxIndex::Entry.new(run_id: id, sandbox_id: "#{mode}:#{id}", mode: mode,
                                                         task_queue: "q", accessor: accessor, recorded_at: "x"))
  end

  define_method(:audited) do |id, kind, detail|
    store.record_audit(Fleet::Registry::AuditEvent.new(run_id: id, kind: kind, detail: detail, created_at: "x"))
  end

  define_method(:kinds) { |id| store.audit_for_run(id).map(&:kind) }

  it "stops the indexed sandbox, revokes its token through revoke_run, clears the index and audits both" do
    indexed("r")
    expect(teardown.call("r")).to be(true)
    expect(backend).to have_received(:stop).with(run_id: "r", sandbox_id: "local:r")
    expect(vault).to have_received(:revoke_run).with(run_id: "r", accessor: "acc-r").once
    expect(index.lookup("r")).to be_nil
    revoked = store.audit_for_run("r").find { |e| e.kind == "credential_revoked" }
    expect(revoked.to_h).to include("actor" => "reaper", "created_at" => "2026-11-09T12:00:00Z",
                                    "detail" => { "kind" => "vault_run_token", "accessor" => "acc-r" })
    swept = store.audit_for_run("r").find { |e| e.kind == "reaper.swept" }
    expect(swept.detail).to eq("sandbox_id" => "local:r", "mode" => "local", "token_revoked" => true)
  end

  it "also revokes a token the audit trail shows issued and never revoked, and skips revoked ones" do
    audited("r", "credential_issued", { "kind" => "vault_run_token", "accessor" => "acc-lost" })
    audited("r", "credential_issued", { "kind" => "vault_run_token", "accessor" => "acc-old" })
    audited("r", "credential_revoked", { "kind" => "vault_run_token", "accessor" => "acc-old" })
    audited("r", "credential_issued", { "kind" => "github", "accessor" => "x" })
    audited("r", "credential_issued", { "kind" => "vault_run_token", "accessor" => 7 })
    expect(teardown.call("r")).to be(false) # nothing indexed
    expect(vault).to have_received(:revoke_run).with(run_id: "r", accessor: "acc-lost").once
    expect(vault).to have_received(:revoke_run).once
    expect(kinds("r")).not_to include("reaper.swept")
  end

  it "still deletes the run's policy and GitHub tokens when no token is outstanding" do
    indexed("r", accessor: nil)
    expect(teardown.call("r")).to be(true)
    expect(vault).to have_received(:revoke_run).with(run_id: "r", accessor: nil)
    expect(store.audit_for_run("r").last.detail["token_revoked"]).to be(false)
    expect(kinds("r")).not_to include("credential_revoked")
  end

  it "stops sandboxes without Vault and revokes nothing in Vault" do
    indexed("r")
    without = described_class.new(store: store, backends: backends, vault: nil, clock: clock)
    expect(without.call("r")).to be(true)
    expect(without.revoke("r", "acc-r")).to eq([])
  end

  it "revokes the run's mount bearers, with or without Vault" do
    bearer, digest = Fleet::Registry::MountTokens.mint
    store.mount_tokens.issue(Fleet::Registry::MountTokenRecord.new(digest: digest, run_id: "r",
                                                                   plan: Factories.run_plan, created_at: "x"))
    store.approval_tokens.issue(Factories.approval_token_record("r"))
    without = described_class.new(store: store, backends: backends, vault: nil, clock: clock)
    without.revoke("r", nil)
    expect(store.mount_tokens.resolve(bearer)).to be_nil
    revoked = store.audit_for_run("r").find { |e| e.kind == "credential_revoked" }
    expect(revoked&.to_h).to include("actor" => "reaper", "detail" => { "kind" => "mcp_mount_token", "count" => 1 })
    expect(store.audit_for_run("r").map(&:detail)).to include("kind" => "approval_token", "count" => 1)
  end

  it "raises for a sandbox whose backend is not configured, before revoking anything" do
    indexed("r", mode: "kubernetes")
    expect { teardown.call("r") }.to raise_error(Fleet::Control::Sandbox::Error, /no backend for mode "kubernetes"/)
    expect(vault).not_to have_received(:revoke_run)
  end
end
