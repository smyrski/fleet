# typed: false
# frozen_string_literal: true

require "fleet/control/slack/blocks"
require "support/slack_helpers"

RSpec.describe Fleet::Control::Slack::Blocks do
  let(:request) { SlackHelpers.approval_request }

  describe ".parse_action" do
    it "reads approve, deny and details action ids and ignores anything else" do
      expect(described_class.parse_action("approve:apr_1")).to eq(%w[approve apr_1])
      expect(described_class.parse_action("deny:apr:2")).to eq(["deny", "apr:2"])
      expect(described_class.parse_action("details:apr_1")).to eq(%w[details apr_1])
      expect(described_class.parse_action("view:apr_1")).to be_nil
      expect(described_class.parse_action("approve:")).to be_nil
      expect(described_class.parse_action("approve")).to be_nil
    end
  end

  describe ".approval" do
    it "lays out the reason, the exact call, the credential, and Approve/Deny/View details buttons" do
      blocks = described_class.approval(request)
      expect(blocks.first.dig("text", "text")).to eq("*Approval requested*\nroll back &lt;the&gt; deploy &amp; retry")
      expect(blocks[1]["fields"].map { |f| f["text"] })
        .to eq(["*Tool*\n`kubectl__rollout_undo`", "*Run*\n`run_1` (turn 3)", "*Credential*\n`k8s-prod`"])
      expect(blocks[2].dig("text", "text")).to include("\"deploy\": \"api\"")
      actions = blocks[3]
      expect(actions["block_id"]).to eq("fleet_approval")
      expect(actions["elements"].map { |b| [b["action_id"], b["style"]] })
        .to eq([%w[approve:apr_1 primary], %w[deny:apr_1 danger], ["details:apr_1", nil]])
      expect(actions["elements"].last["text"]).to eq("type" => "plain_text", "text" => "View details")
      expect(blocks.last["elements"].first["text"])
        .to eq("Request `apr_1` expires 2026-10-31T02:00:00Z. Approvers: <@U0APPROVER>, @payments-oncall")
    end

    it "says who may approve when the request names nobody and shows a missing credential" do
      blocks = described_class.approval(SlackHelpers.approval_request(approvers: [], credential: nil))
      expect(blocks[1]["fields"].last["text"]).to eq("*Credential*\nnone")
      expect(blocks.last["elements"].first["text"]).to end_with("Approvers: anyone who started the run")
    end
  end

  describe "a call escalated for taint" do
    let(:tainted) do
      SlackHelpers.approval_request(tainted_by: ["turn 1: shell kubectl logs `deploy/api` <x>",
                                                 'turn 2: loki__query {"query":"panic"}'])
    end
    let(:section) do
      "*Escalated: the run read untrusted input before this call*\n" \
        "• `turn 1: shell kubectl logs deploy/api &lt;x&gt;`\n• `turn 2: loki__query {\"query\":\"panic\"}`"
    end

    it "names the untrusted inputs in the message and in View details, after the reason" do
      blocks = described_class.approval(tainted)
      expect(blocks[2].dig("text", "text")).to eq(section)
      expect(blocks[3].dig("text", "text")).to start_with("*Arguments*")
      view = described_class.details(tainted, policy: nil, risk: "destructive")
      texts = view["blocks"].map { |b| b.dig("text", "text") }
      expect(texts[3..4]).to eq(["*Reason*\nroll back &lt;the&gt; deploy &amp; retry", section])
      expect(described_class.approval(request).map { |b| b.dig("text", "text").to_s }.join).not_to include("Escalated")
    end
  end

  describe ".decided" do
    it "drops the buttons and names the approver and the note" do
      decision = Fleet::Contracts::ApprovalDecision.new(request_id: "apr_1", approved: true, approver: "U0APPROVER",
                                                        note: "ok <go>")
      blocks = described_class.decided(request, decision)
      expect(blocks.map { |b| b["type"] }).not_to include("actions")
      expect(blocks.last["elements"].first["text"])
        .to eq("*Approved* by <@U0APPROVER> (ok &lt;go&gt;). Request `apr_1`.")
      expect(described_class.decided_text(request,
                                          decision)).to eq("Approved by U0APPROVER: kubectl__rollout_undo (apr_1)")
    end

    it "renders a denial without a note" do
      decision = Fleet::Contracts::ApprovalDecision.new(request_id: "apr_1", approved: false, approver: "ops-bot")
      expect(described_class.decided(request, decision).last["elements"].first["text"])
        .to eq("*Denied* by ops-bot. Request `apr_1`.")
      expect(described_class.decided_text(request, decision)).to start_with("Denied by ops-bot")
    end
  end

  describe ".details" do
    let(:policy) { Fleet::Contracts::PolicyDecision.new(action: "require_approval", source: "yaml", reason: "a <b>") }

    it "builds a modal with the full arguments, the policy decision, the risk and the credential" do
      long = SlackHelpers.approval_request(
        call: Fleet::Contracts::ToolCall.new(id: "c1", name: "kubectl__apply",
                                             arguments: { "manifest" => "x" * 4000, "api_token" => "s3cr3t" })
      )
      view = described_class.details(long, policy: policy, risk: "destructive")
      expect(view).to include("type" => "modal", "callback_id" => "fleet_approval_details",
                              "private_metadata" => "apr_1",
                              "title" => { "type" => "plain_text", "text" => "Approval details" })
      texts = view["blocks"].map { |b| b.dig("text", "text") || b["fields"]&.map { |f| f["text"] } }
      expect(texts[0]).to eq("*kubectl__apply* for run `run_1` (turn 3)")
      expect(texts[1]).to eq(["*Risk*\n`destructive`", "*Credential*\n`k8s-prod`"])
      expect(texts[2]).to eq("*Policy decision*\n`require_approval` (yaml): a &lt;b&gt;")
      expect(texts[3]).to eq("*Reason*\nroll back &lt;the&gt; deploy &amp; retry")
      arguments = view["blocks"][4..-2].map { |b| b.dig("text", "text") }
      expect(arguments.size).to eq(2)
      expect(arguments.first).to start_with("*Arguments*\n```{")
      expect(arguments.join.scan("x").size).to eq(4000)
      expect(arguments.join).to include('"api_token": "[redacted]"')
      expect(arguments.join).not_to include("s3cr3t")
      expect(view["blocks"].last["elements"].first["text"]).to start_with("Request `apr_1` expires")
    end

    it "says what is unknown and caps very long arguments" do
      huge = SlackHelpers.approval_request(
        credential: nil,
        call: Fleet::Contracts::ToolCall.new(id: "c1", name: "x", arguments: { "a" => "y" * 120_000 })
      )
      view = described_class.details(huge, policy: nil, risk: nil)
      texts = view["blocks"].map { |b| b.dig("text", "text") || b["fields"]&.map { |f| f["text"] } }
      expect(texts[1]).to eq(["*Risk*\nunknown", "*Credential*\nnone"])
      expect(texts[2]).to eq("*Policy decision*\nnot recorded")
      expect(view["blocks"].size).to eq(4 + 40 + 2)
      expect(view["blocks"][-2]["elements"].first["text"]).to match(/\A… \d+ more characters not shown\z/)
      empty = Fleet::Contracts::PolicyDecision.new(action: "allow", source: "appa")
      expect(described_class.policy_text(empty)).to eq("`allow` (appa)")
    end
  end

  it "redacts secret-looking keys at any depth" do
    redacted = described_class.redact({ "password" => "p", "nested" => [{ "Authorization" => "Bearer x", "n" => 1 }],
                                        "command" => "ls" })
    expect(redacted).to eq("password" => "[redacted]", "nested" => [{ "Authorization" => "[redacted]", "n" => 1 }],
                           "command" => "ls")
    expect(described_class.arguments({ "token" => "t" })).to eq(%({\n  "token": "[redacted]"\n}))
  end

  it "truncates long arguments and summarizes the request as text" do
    expect(described_class.arguments({ "a" => "x" * 50 }, max: 10)).to match(/\A.{10}\n… \(truncated, \d+ chars\)\z/m)
    expect(described_class.approval_text(request))
      .to eq("Approval requested: kubectl__rollout_undo for run run_1 (apr_1)")
  end
end
