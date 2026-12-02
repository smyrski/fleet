# typed: false
# frozen_string_literal: true

require "support/gateway_requests"

# Shared setup for web UI request specs: the gateway runtime (store, Temporal client double,
# launcher) plus a configured UI password and builders for registry rows the UI renders.
RSpec.shared_context "with the ui runtime" do
  include_context "with the gateway runtime"

  before do
    Ui::Runtime.reset!
    Ui::Runtime.authenticator = Ui::PasswordAuthenticator.new(password: "ui-secret")
  end

  after { Ui::Runtime.reset! }

  define_method(:basic) do |name, password|
    { "Authorization" => "Basic #{["#{name}:#{password}"].pack('m0')}" }
  end

  define_method(:as_alice) { basic("alice", "ui-secret") }

  # OIDC sign-in through the proxy: switches the runtime to the proxy authenticator and
  # returns the headers the proxy would forward for `user` in `groups`.
  define_method(:as_oidc) do |user, groups|
    Ui::Runtime.authenticator = Ui::ProxyAuthenticator.new(secret: "proxy-secret")
    { "X-Fleet-Proxy-Secret" => "proxy-secret", "X-Forwarded-Email" => user, "X-Forwarded-Groups" => groups.join(",") }
  end

  define_method(:now) { Time.current.iso8601 }

  define_method(:workflow_id_for) { |run_id| "agent:payments/k8s-alert-triage:#{run_id}" }

  # A run as the gateway leaves it: the run row, naming its workflow unless
  # `workflow: false`, and the trigger_accepted audit event with the trigger's source (it
  # names no workflow: signals go by the row).
  define_method(:seed_run) do |run_id: "run_1", workflow: true, **overrides|
    named = workflow ? { workflow_id: workflow_id_for(run_id), workflow_namespace: "default" } : {}
    store.create_run(Factories.run_record(run_id: run_id, **named, **overrides))
    audit(run_id, "trigger_accepted", { "source" => "api", "trigger_id" => "evt_1" }, actor: "user:u1") if workflow
    run_id
  end

  define_method(:audit) do |run_id, kind, detail = {}, actor: "platform"|
    store.record_audit(Fleet::Registry::AuditEvent.new(run_id: run_id, kind: kind, actor: actor, detail: detail,
                                                       created_at: now))
  end

  define_method(:message) do |run_id, seq, role, epoch: 0, **overrides|
    store.append_message(Fleet::Registry::MessageRecord.new(id: "#{run_id}:#{epoch}:#{seq}", run_id: run_id,
                                                            epoch: epoch, seq: seq, role: role, created_at: now,
                                                            **overrides))
  end

  # A ledger row; overrides: cost_usd_micros, agent, created_at, model.
  define_method(:cost) do |run_id, turn, **overrides|
    defaults = { run_id: run_id, turn: turn, agent: Factories.agent_ref, root_run_id: run_id, provider: "anthropic",
                 model: "claude-sonnet-5-5", usage: Fleet::Contracts::Usage.new(input_tokens: 100, output_tokens: 20),
                 cost_usd_micros: 10_000, latency_ms: 250, created_at: now }
    store.record_cost(Fleet::Registry::CostRecord.new(**defaults, **overrides))
  end

  define_method(:tool_call) do |run_id, turn, **overrides|
    call = Fleet::Contracts::ToolCall.new(id: "call_#{turn}", name: "loki__query", arguments: { "q" => "{app}" })
    defaults = { run_id: run_id, turn: turn, call: call, idempotency_key: "#{run_id}:#{turn}:call_#{turn}",
                 status: "finished", created_at: now }
    store.record_tool_call(Fleet::Registry::ToolCallRecord.new(**defaults, **overrides))
  end

  define_method(:approval_request) do |run_id, id: "#{run_id}:1:call_1", **overrides|
    call = Fleet::Contracts::ToolCall.new(id: "call_1", name: "k8s__delete_pod", arguments: { "pod" => "api-1" })
    defaults = { id: id, run_id: run_id, turn: 1, call: call, reason: "destructive tool", credential: "k8s-admin",
                 expires_at: (Time.current + 600).iso8601 }
    Fleet::Contracts::ApprovalRequest.new(**defaults, **overrides)
  end

  define_method(:record_approval) do |request, decision: nil|
    store.record_approval(Fleet::Registry::ApprovalRecord.new(request: request, decision: decision, created_at: now))
    audit(request.run_id, "approval.requested", { "request_id" => request.id, "call" => request.call.to_h })
    request
  end
end
