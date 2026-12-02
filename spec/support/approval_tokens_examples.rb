# typed: false
# frozen_string_literal: true

require "fleet/registry"

# Single-use approval tokens (Registry::ApprovalTokens), for every store. `store` is the subject.
RSpec.shared_examples "registry approval tokens" do
  let(:tokens) { store.approval_tokens }
  let(:args_digest) { Fleet::Registry::ApprovalTokens.args_digest({ "name" => "api" }, []) }

  define_method(:issue) do |approval_id: "run_1:1:toolu_1", call_id: "toolu_1", expires_at: "2026-11-13T13:00:00Z"|
    token, digest = Fleet::Registry::ApprovalTokens.mint
    issued = tokens.issue(Fleet::Registry::ApprovalTokenRecord.new(
                            digest: digest, approval_id: approval_id, run_id: "run_1", call_id: call_id,
                            tool: "rollout_undo", args_digest: args_digest, issued_at: "2026-11-13T12:00:00Z",
                            expires_at: expires_at
                          ))
    [token, issued]
  end

  # rubocop:disable-next Metrics/ParameterLists
  define_method(:consume) do |token, key: "k1", call_id: "toolu_1", tool: "rollout_undo", now: "2026-11-13T12:30:00Z",
                              digest: args_digest|
    tokens.consume(token: token, run_id: "run_1", call_id: call_id, tool: tool, args_digest: digest, key: key,
                   now: now)
  end

  it "consumes a token once, answers a retry under the same key with the recorded result, refuses others" do
    token, issued = issue
    expect(issued).to be(true)
    expect(consume(token).then { |c| [c.status, c.result] }).to eq(["fresh", nil])
    expect(consume(token).then { |c| [c.status, c.result] }).to eq(["retry", nil])
    tokens.record_result(token: token, key: "k1", result: "done")
    tokens.record_result(token: token, key: "k2", result: "ignored")
    expect(consume(token).then { |c| [c.status, c.result] }).to eq(%w[retry done])
    expect(consume(token, key: "k2")).to be_nil
    expect(consume("unknown")).to be_nil
  end

  it "refuses a token bound to another call, tool or arguments, one past its expiry, and a revoked one" do
    token, = issue
    expect(consume(token, call_id: "toolu_2")).to be_nil
    expect(consume(token, tool: "scale")).to be_nil
    expect(consume(token, digest: "other")).to be_nil
    expect(consume(token, now: "2026-11-13T13:00:00Z")).to be_nil
    expect(tokens.revoke_run("run_1", now: "2026-11-13T12:10:00Z")).to eq(1)
    expect(tokens.revoke_run("run_1", now: "2026-11-13T12:10:00Z")).to eq(0)
    expect(consume(token)).to be_nil
  end

  it "replaces an unconsumed token of the same approval and issues none once it was consumed" do
    first, = issue
    second, = issue
    expect(consume(first)).to be_nil
    expect(consume(second)&.status).to eq("fresh")
    third, issued = issue
    expect(issued).to be(false)
    expect(consume(third)).to be_nil
  end

  it "digests arguments without the pinned ones, in any key order" do
    a = Fleet::Registry::ApprovalTokens.args_digest({ "b" => [{ "y" => 1, "x" => 2 }], "a" => 1, "ns" => "p" }, ["ns"])
    b = Fleet::Registry::ApprovalTokens.args_digest({ a: 1, b: [{ x: 2, y: 1 }] }, [])
    expect(a).to eq(b)
  end
end
