# typed: false
# frozen_string_literal: true

require "fleet"
require "support/factories"

RSpec.describe Fleet::MCP::RunContext do
  let(:store) { Fleet::Registry::MemoryStore.new }
  let(:leased) { [] }
  let(:modes) { [] }
  let(:read_engine) { "kubernetes" }
  let(:credentials) do
    instance_double(Fleet::MCP::ServiceCredentials).tap do |double|
      allow(double).to receive(:lease) do |run_id, spec, **opts|
        leased << [run_id, spec.name]
        modes << opts[:read_only]
        Fleet::MCP::Lease.new(name: spec.name, engine: spec.engine, fields: { "token" => "t-#{spec.name}" })
      end
    end
  end
  let(:plan) do
    c = Fleet::Contracts
    Factories.run_plan(
      tools: [Factories.tool_schema(name: "k8s__get", server: "k8s", risk: "read",
                                    pinned_arguments: { "namespace" => "payments" },
                                    input_schema: { "type" => "object",
                                                    "properties" => { "kind" => { "type" => "string",
                                                                                  "enum" => %w[pods events] },
                                                                      "name" => { "type" => "string" },
                                                                      "labels" => { "type" => "array",
                                                                                    "items" => { "enum" => %w[a b] } },
                                                                      "plain" => { "type" => "array", "items" => "x" },
                                                                      "odd" => true } }),
              Factories.tool_schema(name: "k8s__rollout_undo", server: "k8s", risk: "write",
                                    pinned_arguments: { "namespace" => "payments" }),
              Factories.tool_schema(name: "k8s__both", server: "k8s", risk: "destructive"),
              Factories.tool_schema(name: "other__get", server: "other")],
      credentials: [c::CredentialSpec.new(name: "k8s-ro", engine: read_engine, role: "ro", namespace: "payments"),
                    c::CredentialSpec.new(name: "k8s-rw", engine: "kubernetes", role: "rw", namespace: "payments",
                                          require_approval: true)],
      mcp_servers: [c::McpServerSpec.new(name: "k8s", transport: "streamable", service: true,
                                         credentials: ["k8s-ro"], write_credentials: ["k8s-rw"])]
    )
  end

  # rubocop:disable-next Metrics/ParameterLists
  define_method(:context) do |call_id: "toolu_1", token: nil, key: "run_1:2:toolu_1", server: "k8s", with: credentials,
                              plan: self.plan|
    call = described_class::CallInfo.new(id: call_id, approval_token: token, idempotency_key: key)
    described_class.new(run_id: "run_1", server: server, plan: plan, call: call, store: store, credentials: with,
                        clock: -> { Time.utc(2026, 11, 13, 12) })
  end

  # Issues a token as control does for a granted approval of `call_id` with `args`.
  define_method(:approve) do |call_id: "toolu_1", tool: "rollout_undo", args: { "name" => "api" },
                              expires: "2026-11-13T13:00:00Z"|
    token, digest = Fleet::Registry::ApprovalTokens.mint
    store.approval_tokens.issue(Fleet::Registry::ApprovalTokenRecord.new(
                                  digest: digest, approval_id: "run_1:1:#{call_id}:#{token[0, 4]}", run_id: "run_1",
                                  call_id: call_id, tool: tool, issued_at: "2026-11-13T11:00:00Z", expires_at: expires,
                                  args_digest: Fleet::Registry::ApprovalTokens.args_digest(args, ["namespace"])
                                ))
    token
  end

  it "exposes the run, the server's binding, its tools' pins and credentials, never a value" do
    ctx = context
    expect([ctx.run_id, ctx.server, ctx.call_id, ctx.plan]).to eq(["run_1", "k8s", "toolu_1", plan])
    expect([ctx.binding.read, ctx.binding.write]).to eq([["k8s-ro"], ["k8s-rw"]])
    expect(ctx.constraints("get")).to eq("namespace" => "payments")
    expect(ctx.constraints("nope")).to eq({})
    expect(ctx.credentials_for("get")).to eq(["k8s-ro"])
    expect(ctx.credentials_for("rollout_undo")).to eq(["k8s-rw"])
    expect(ctx.credentials_for("nope")).to eq([])
    expect(ctx.inspect).to eq("#<Fleet::MCP::RunContext run_id=run_1 server=k8s call_id=toolu_1>")
    expect(ctx.to_s).to eq(ctx.inspect)
    unbound = context(server: "other")
    expect([unbound.binding.read, unbound.binding.write, unbound.credentials_for("get")]).to eq([[], [], []])
  end

  it "refuses a tool the run was not given, a changed pin and a value outside an enum" do
    ctx = context
    expect do
      ctx.check!("delete_pod", {})
    end.to raise_error(described_class::Refused, "run run_1 may not call k8s.delete_pod")
    expect { ctx.check!("get", { namespace: "kube-system" }) }
      .to raise_error(described_class::Refused, 'k8s.get: namespace is pinned to "payments" for this agent')
    expect { ctx.check!("get", { namespace: "payments", kind: "secrets" }) }
      .to raise_error(described_class::Refused, 'k8s.get: kind must be one of ["pods","events"]')
    expect { ctx.check!("get", { namespace: "payments", kind: "pods", name: "x" }) }.not_to raise_error
    expect { ctx.check!("get", { namespace: "payments" }) }.not_to raise_error
    expect { ctx.check!("get", { namespace: "payments", labels: %w[a b], plain: %w[z] }) }.not_to raise_error
    expect { ctx.check!("get", { namespace: "payments", labels: %w[a c] }) }
      .to raise_error(described_class::Refused, 'k8s.get: every labels must be one of ["a","b"]')
  end

  it "leases a read tool's credential at use" do
    lease = context.lease("get", { namespace: "payments" })
    expect(lease.value).to eq("t-k8s-ro")
    expect(leased).to eq([%w[run_1 k8s-ro]])
    expect(modes).to eq([nil]) # read_only is a github credential's concern only
  end

  describe "with a github read credential" do
    let(:read_engine) { "github" }

    it "leases it read-only for a read call, a generic tool's read included" do
      ctx = context
      ctx.lease("get", { namespace: "payments" })
      ctx.leases("rollout_undo", { namespace: "payments" }, risk: "read")
      expect(modes).to eq([true, true])
    end
  end

  describe "single-use approval tokens" do
    let(:args) { { namespace: "payments", name: "api" } }

    it "leases a gated credential only with this call's token, and runs the call once" do
      expect { context.lease("rollout_undo", args) }
        .to raise_error(described_class::Refused, /needs this call's approval token; none was sent/)
      token = approve
      ctx = context(token: token)
      expect(ctx.gated?("rollout_undo")).to be(true)
      ran = []
      result = ctx.once("rollout_undo", args) do
        ran << ctx.lease("rollout_undo", args).value
        "rolled back"
      end
      expect([result, ran]).to eq(["rolled back", ["t-k8s-rw"]])
      # A Temporal retry of the same attempt: same key, the first answer, no second effect.
      again = context(token: token).once("rollout_undo", args) { (ran << "again") && "twice" }
      expect([again, ran]).to eq(["rolled back", ["t-k8s-rw"]])
      # A replay under another key is refused.
      expect { context(token: token, key: "run_1:3:toolu_1").once("rollout_undo", args) { "replayed" } }
        .to raise_error(described_class::Refused, /not valid for this call/)
    end

    it "runs a retry again when the first attempt recorded nothing" do
      token = approve
      context(token: token).consume_approval!("rollout_undo", args)
      expect(context(token: token).once("rollout_undo", args) { "second try" }).to eq("second try")
    end

    it "refuses a token used for another call id, tool or arguments, a missing key, or one past its expiry" do
      token = approve
      expect { context(token: token, call_id: "toolu_2").consume_approval!("rollout_undo", args) }
        .to raise_error(described_class::Refused)
      expect { context(token: token).consume_approval!("both", args) }.to raise_error(described_class::Refused)
      expect { context(token: token).consume_approval!("rollout_undo", args.merge(name: "web")) }
        .to raise_error(described_class::Refused)
      expect { context(token: token, key: nil).consume_approval!("rollout_undo", args) }
        .to raise_error(described_class::Refused, /none was sent/)
      expect { context(token: token, call_id: nil).consume_approval!("rollout_undo", args) }
        .to raise_error(described_class::Refused, /none was sent/)
      expired = approve(call_id: "toolu_9", expires: "2026-11-13T11:30:00Z")
      expect { context(token: expired, call_id: "toolu_9").consume_approval!("rollout_undo", args) }
        .to raise_error(described_class::Refused)
      # A pinned argument the sandbox adds does not change what the token is bound to.
      expect(context(token: token).consume_approval!("rollout_undo", { name: "api" }).status).to eq("fresh")
    end

    it "consumes once per request, and lets ungated calls without a token through" do
      token = approve
      ctx = context(token: token)
      first = ctx.consume_approval!("rollout_undo", args)
      expect(ctx.consume_approval!("rollout_undo", args)).to equal(first)
      expect(context.once("get", { namespace: "payments" }) { "listed" }).to eq("listed")
    end
  end

  it "refuses a lease it cannot make: an undeclared credential, several of them, or no Vault" do
    broken = Fleet::Contracts::RunPlan.from_hash(plan.to_h.merge("credentials" => []))
    expect(context(plan: broken).gated?("rollout_undo")).to be(false)
    expect { context(plan: broken).lease("get") }
      .to raise_error(described_class::Refused, "credential k8s-ro is bound to k8s but not declared by the plan")
    expect { context(with: nil).lease("get") }
      .to raise_error(described_class::Refused, /no Vault configured/)
    expect { context.lease("nope") }.to raise_error(described_class::Refused, /runs with 0 credentials; use #leases/)
    expect(context.leases("nope")).to eq([])
  end

  it "is found on an MCP server context only when a mount put it there" do
    ctx = context
    with = Struct.new(:auth_info)
    expect(described_class.from(with.new(ctx))).to equal(ctx)
    expect(described_class.from(with.new("other"))).to be_nil
    expect(described_class.from(nil)).to be_nil
    expect(described_class.require!(with.new(ctx))).to equal(ctx)
    expect { described_class.require!(nil) }.to raise_error(described_class::Refused, /through the platform mount/)
  end
end
