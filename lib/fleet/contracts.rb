# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/money"

module Fleet
  # Typed contracts shared by every component. These cross process boundaries (Temporal
  # payloads, HTTP bodies, the bundle manifest), so each struct is a plain T::Struct that
  # round-trips through `serialize` / `from_hash` with string keys. Nothing here carries
  # secrets: credentials are referenced by name, never by value (design §10).
  module Contracts
    # Mixin giving structs symmetric hash conversion for payloads.
    module Serializable
      extend T::Sig
      extend T::Helpers

      requires_ancestor { T::Struct }

      sig { returns(T::Hash[String, T.untyped]) }
      def to_h
        T.unsafe(self).serialize
      end
    end

    # ---- agent definition, resolved -------------------------------------------------

    class AgentRef < T::Struct
      include Serializable

      const :team, String
      const :name, String

      extend T::Sig

      sig { returns(String) }
      def to_s
        "#{team}/#{name}"
      end
    end

    class ModelParams < T::Struct
      include Serializable

      const :temperature, T.nilable(Float), default: nil
      const :max_output_tokens, Integer, default: 4096
    end

    class ModelSpec < T::Struct
      include Serializable

      const :primary, String # alias or provider/model
      const :fallbacks, T::Array[String], default: []
      const :params, ModelParams, default: ModelParams.new
    end

    class Budget < T::Struct
      include Serializable

      const :max_usd_micros, Integer # agent.yaml `max_usd`, parsed exactly (Fleet::Money)
      const :max_turns, Integer
      const :max_tool_calls, Integer
      const :max_wallclock_seconds, Integer
      const :on_exhausted, String, default: "summarize_and_stop" # summarize_and_stop | stop | downgrade_model
    end

    # Risk classes from the tool catalog (design §9.2).
    module Risk
      READ = "read"
      WRITE = "write"
      DESTRUCTIVE = "destructive"
      ALL = T.let([READ, WRITE, DESTRUCTIVE].freeze, T::Array[String])
    end

    # One tool as the model sees it, after allowlists and constraints are applied.
    class ToolSchema < T::Struct
      include Serializable

      const :name, String                         # "server__tool", "shell", "scripts__x", builtin name
      const :description, String
      const :input_schema, T::Hash[String, T.untyped]
      const :risk, String, default: Risk::READ
      const :requires_approval, T::Boolean, default: false
      const :idempotent, T::Boolean, default: true
      const :timeout_seconds, Integer, default: 60
      const :max_output_bytes, Integer, default: 32_768
      const :source, String, default: "mcp"       # mcp | builtin | shell | scripts
      const :server, T.nilable(String), default: nil
      const :pinned_arguments, T::Hash[String, T.untyped], default: {}
    end

    class CliPolicy < T::Struct
      include Serializable

      const :allow, T::Array[String], default: []
      const :require_approval, T::Array[String], default: []
      const :deny, T::Array[String], default: []
    end

    class SkillRef < T::Struct
      include Serializable

      const :name, String
      const :description, String
      const :path, String                         # relative to bundle root
    end

    class CredentialSpec < T::Struct
      include Serializable

      const :name, String
      const :engine, String                       # kubernetes | aws | database | kv | github | pki
      const :role, T.nilable(String), default: nil
      const :path, T.nilable(String), default: nil
      const :ttl_seconds, Integer, default: 1800
      const :require_approval, T::Boolean, default: false
      const :inject, T::Hash[String, String], default: {} # env var or file name => template
      # database: the credential-free Postgres URL the leased user connects to.
      const :target, T.nilable(String), default: nil
      # aws: the region the sandbox's AWS_REGION names.
      const :region, T.nilable(String), default: nil
      # kubernetes: the namespace the engine issues the service account token in (Vault's
      # `kubernetes_namespace` on the creds request).
      const :namespace, T.nilable(String), default: nil
      # kubernetes: the cluster the credential is for, by its name in the platform's cluster
      # config (FLEET_K8S_CLUSTERS, deploy/platform/values.yaml `kubernetes.clusters`); nil is
      # the `default` cluster. It selects the Vault mount (CredentialRules.kubernetes_mount) and,
      # in the kubernetes tool service, the API server and CA.
      const :cluster, T.nilable(String), default: nil
      # github: `owner/name` repositories and `permission => read|write|admin` the
      # installation token is scoped to (design §10).
      const :repos, T::Array[String], default: []
      const :permissions, T::Hash[String, String], default: {}
    end

    # The reference a catalog server's `inject` variable holds in the plan (design §9.2):
    # `{{ credential.<name> }}`. The sandbox replaces it with that credential's leased value
    # when it opens the server, and refuses to start a process or send a header that still
    # carries any `{{ ... }}`.
    module CredentialRef
      extend T::Sig

      PATTERN = /\A\{\{\s*credential\.([a-z0-9](?:[a-z0-9-]*[a-z0-9])?)\s*\}\}\z/
      ANY_TEMPLATE = /\{\{.*?\}\}/m

      sig { params(name: String).returns(String) }
      def self.placeholder(name)
        "{{ credential.#{name} }}"
      end

      # The credential name `value` refers to, or nil when it is not a reference.
      sig { params(value: String).returns(T.nilable(String)) }
      def self.name_in(value)
        PATTERN.match(value)&.[](1)
      end

      sig { params(value: String).returns(T::Boolean) }
      def self.template?(value)
        ANY_TEMPLATE.match?(value)
      end
    end

    # One MCP server of a run (design §9.2). `credentials` is the read binding: what every
    # tool of the server runs with, unless the server is a platform tool service whose
    # write binding (`write_credentials`) names others for its write and destructive tools.
    #
    # A platform tool service (`service`, ADR-0011) is a built-in catalog server mounted in
    # the control plane. It leases its bound credentials itself, with the run's tool token,
    # and the sandbox reaches it with the run's mount bearer, so its credentials never enter
    # the sandbox and its `env` carries no credential placeholder. Any other server receives
    # its bound credential from the sandbox (ADR-0010): its `env` inject variables hold
    # CredentialRef placeholders.
    class McpServerSpec < T::Struct
      include Serializable

      const :name, String
      const :transport, String # stdio | streamable
      const :command, T::Array[String], default: []
      const :url, T.nilable(String), default: nil
      const :env, T::Hash[String, String], default: {} # inject vars hold CredentialRef placeholders
      const :credentials, T::Array[String], default: []
      const :write_credentials, T::Array[String], default: []
      const :service, T::Boolean, default: false

      extend T::Sig

      # Every credential name the server is bound to, read and write.
      sig { returns(T::Array[String]) }
      def all_credentials
        (credentials + write_credentials).uniq
      end

      # The credential names a tool of `risk` runs with: the write binding for a write or
      # destructive tool when there is one, otherwise the read binding.
      sig { params(risk: String).returns(T::Array[String]) }
      def credentials_for(risk)
        risk == Risk::READ || write_credentials.empty? ? credentials : write_credentials
      end
    end

    # What the `shell` tool may run (design §9.3, ADR-0011): text tools only. The shell gets
    # no credentials and every sandbox uses the platform base image, so there is no CLI to
    # pin or bind.
    module ShellCommands
      TEXT_TOOLS = %w[
        awk base64 basename cat column comm cut date diff dirname echo egrep expand fgrep fold grep head join jq
        nl paste printf rev sed seq sort tac tail tr uniq wc yq
      ].freeze
    end

    class SandboxSpec < T::Struct
      include Serializable

      const :cli, T::Array[String], default: [] # the shell's text tools
      const :egress, T::Array[String], default: []
      const :isolation, String, default: "strong" # strong | standard
      const :lifetime, String, default: "per_run"
      const :scratch_bytes, Integer, default: 512 * 1024 * 1024
      const :cpu, String, default: "1"
      const :memory, String, default: "2Gi"
    end

    # Cross-run caps enforced by the control plane ledger (design §13), as micro-USD per
    # window (agent.yaml `daily_usd` / `monthly_usd`, parsed exactly by Fleet::Money).
    class QuotaSpec < T::Struct
      include Serializable

      const :daily_usd_micros, T.nilable(Integer), default: nil
      const :monthly_usd_micros, T.nilable(Integer), default: nil
    end

    class ApprovalSpec < T::Struct
      include Serializable

      const :approvers, T::Array[String], default: []
      const :channel, T.nilable(String), default: nil
      const :timeout_seconds, Integer, default: 1800
      const :on_timeout, String, default: "deny"
    end

    class SubagentSpec < T::Struct
      include Serializable

      const :enabled, T::Boolean, default: false
      const :max_depth, Integer, default: 2
      const :max_concurrent, Integer, default: 3
      const :max_total, Integer, default: 10
      const :allowed, T::Array[String], default: [] # agent names (same team) or `team/name`
      # The most of the parent's remaining budget one child may receive, in parts per million
      # (agent.yaml `budget_share` 0.5 is 500_000), so the carve is integer math.
      const :budget_share_ppm, Integer, default: 500_000
      const :verbose, T::Boolean, default: false # children also post progress to the conversation
    end

    class FlowPolicySpec < T::Struct
      include Serializable

      const :enforcement, String, default: "observe" # enforce | observe
      const :principal, String, default: "trigger"
      const :sanitizers, T::Array[String], default: []
      const :authorities, T::Array[String], default: []
    end

    # The trust half of the run's OpenAPPA contracts (design §9.6, §16 "Taint"), resolved at
    # bundle build from the same contracts the generated `appa.toml` carries, so the
    # workflow's taint escalation and the runtime cannot read different policies.
    # `trust_chain` is the platform's, lowest first; `lowers` names the tools whose result
    # lowers the run's trust (contract `delta.trust`) and `requires` the tools a call of
    # which needs a rank (contract `requires.trust`). `start` is the rank every run starts
    # at, the trust of the policy's `deployment.starting_label` (ADR-0012: a run's trigger
    # payload is external content, so runs start untrusted); nil, the chain's top, only in
    # plans built before that.
    class TaintSpec < T::Struct
      include Serializable

      const :trust_chain, T::Array[String], default: []
      const :lowers, T::Hash[String, String], default: {}
      const :requires, T::Hash[String, String], default: {}
      const :start, T.nilable(String), default: nil
    end

    # Everything a run needs, resolved from agent.yaml + catalog at bundle build time.
    # Produced by the controller into manifest.json; consumed by gateway and workflow.
    class RunPlan < T::Struct
      include Serializable

      const :agent, AgentRef
      const :bundle_hash, String
      const :system_prompt, String
      const :skills, T::Array[SkillRef], default: []
      const :model, ModelSpec
      const :tools, T::Array[ToolSchema], default: []
      const :mcp_servers, T::Array[McpServerSpec], default: []
      const :cli_policy, CliPolicy, default: CliPolicy.new
      const :credentials, T::Array[CredentialSpec], default: []
      const :sandbox, SandboxSpec
      const :budget, Budget
      const :quotas, QuotaSpec, default: QuotaSpec.new
      const :approvals, ApprovalSpec, default: ApprovalSpec.new
      const :subagents, SubagentSpec, default: SubagentSpec.new
      const :flow_policy, FlowPolicySpec, default: FlowPolicySpec.new
      const :taint, TaintSpec, default: TaintSpec.new
      const :output_channel, T.nilable(String), default: nil
      # agent.yaml `metadata.description` (or agent.md's front matter `summary`) and
      # `metadata.owners`, for the web UI's agent catalog; the run itself never reads them.
      const :description, String, default: ""
      const :owners, T::Array[String], default: []
    end

    # ---- triggers ---------------------------------------------------------------------

    class Caller < T::Struct
      include Serializable

      const :type, String                         # service | user | workflow | schedule
      const :id, String
    end

    class Conversation < T::Struct
      include Serializable

      const :type, String                         # slack_thread | none
      const :channel, T.nilable(String), default: nil
      const :thread, T.nilable(String), default: nil
    end

    class TriggerEvent < T::Struct
      include Serializable

      const :id, String
      const :source, String # alertmanager, grafana, pagerduty, slack, github, schedule, api, database, queue
      const :received_at, String                  # ISO8601
      const :agent, AgentRef
      const :dedupe_key, String
      const :caller, Caller
      const :conversation, T.nilable(Conversation), default: nil
      const :payload, T::Hash[String, T.untyped], default: {}
      const :labels, T::Hash[String, String], default: {}
      const :priority, String, default: "normal"  # critical | normal | low
    end

    # ---- run lifecycle ----------------------------------------------------------------

    class Lineage < T::Struct
      include Serializable

      const :root_run_id, String
      const :parent_run_id, T.nilable(String), default: nil
      const :depth, Integer, default: 0
      const :spawn_binding, T.nilable(String), default: nil
    end

    # Input to AgentRunWorkflow.
    class RunInput < T::Struct
      include Serializable

      const :run_id, String
      const :plan, RunPlan
      const :trigger, TriggerEvent
      const :lineage, Lineage
      const :task, T.nilable(String), default: nil      # for subagents: the delegated task
      const :bundle_uri, String                         # where the sandbox fetches the bundle
      # A subagent of a parent without `subagents.verbose`: its progress and final message go
      # to its transcript only, not the conversation (design §12). Approvals still post there.
      const :quiet, T::Boolean, default: false
      # A subagent starts with its parent's taint at the spawn (design §12, §16): the trust
      # rank the parent held and the untrusted inputs behind it.
      const :trust, T.nilable(String), default: nil
      const :tainted_by, T::Array[String], default: []
    end

    module RunStatus
      PENDING = "pending"
      RUNNING = "running"
      WAITING_HUMAN = "waiting_human"
      WAITING_APPROVAL = "waiting_approval"
      SUCCEEDED = "succeeded"
      FAILED = "failed"
      CANCELED = "canceled"
      BUDGET_EXHAUSTED = "budget_exhausted"
      ALL = T.let([PENDING, RUNNING, WAITING_HUMAN, WAITING_APPROVAL, SUCCEEDED, FAILED, CANCELED,
                   BUDGET_EXHAUSTED].freeze, T::Array[String])
    end

    class RunOutcome < T::Struct
      include Serializable

      const :status, String
      const :summary, String, default: ""
      const :actions_taken, T::Array[String], default: []
      const :spend_usd_micros, Integer, default: 0
      const :turns, Integer, default: 0
      const :tool_calls, Integer, default: 0
      # The run's taint when it ended (State#trust, #tainted_by): a parent takes a child's
      # with its answer.
      const :trust, T.nilable(String), default: nil
      const :tainted_by, T::Array[String], default: []
    end

    # ---- LLM activity -----------------------------------------------------------------

    class Usage < T::Struct
      include Serializable

      const :input_tokens, Integer, default: 0
      const :output_tokens, Integer, default: 0
      const :cached_tokens, Integer, default: 0
      const :cache_creation_tokens, Integer, default: 0
    end

    class ToolCall < T::Struct
      include Serializable

      const :id, String
      const :name, String
      const :arguments, T::Hash[String, T.untyped], default: {}
    end

    class LlmCompleteInput < T::Struct
      include Serializable

      const :run_id, String
      const :turn, Integer
      const :model, ModelSpec
      const :tools, T::Array[ToolSchema], default: []
      const :budget_remaining_usd_micros, Integer
      const :no_tools_final_turn, T::Boolean, default: false # summarize_and_stop path
    end

    class LlmCompleteOutput < T::Struct
      include Serializable

      const :message_id, String
      const :text, String, default: ""
      const :tool_calls, T::Array[ToolCall], default: []
      const :usage, Usage
      const :model_used, String
      const :provider, String
      const :cost_usd_micros, Integer
      const :stop_reason, String, default: "end_turn"
      const :context_window, T.nilable(Integer), default: nil # of the model that answered, when known
    end

    # ---- tool activity ----------------------------------------------------------------

    module ToolStatus
      OK = "ok"
      DENIED = "denied"
      ERROR = "error"
      UNKNOWN_OUTCOME = "unknown_outcome" # mutating call interrupted; do not retry
      TIMEOUT = "timeout"
      # An `execute_remedy_plan` whose authority consult opened (or found) an approval nobody
      # decided yet; `approval_id` names it and the workflow waits for it (design §9.6).
      AWAITING_APPROVAL = "awaiting_approval"
    end

    class Remedy < T::Struct
      include Serializable

      const :kind, String # authority | sanitizer | withhold | subagent
      const :name, T.nilable(String), default: nil
      const :offer_id, T.nilable(String), default: nil
      const :hint, T.nilable(String), default: nil
    end

    # Decision from the YAML policy (workflow-side, pure) or OpenAPPA (sandbox-side).
    class PolicyDecision < T::Struct
      include Serializable

      const :action, String                       # allow | deny | require_approval | observe
      const :source, String                       # yaml | appa
      const :reason, String, default: ""
      const :remedies, T::Array[Remedy], default: []
    end

    class ToolInvokeInput < T::Struct
      include Serializable

      const :run_id, String
      const :turn, Integer
      const :call, ToolCall
      const :tool, ToolSchema
      const :idempotency_key, String
      const :approved, T::Boolean, default: false
      const :approval_id, T.nilable(String), default: nil
      # The single-use approval token of this approved call (Registry::ApprovalTokens): the
      # sandbox hands it to a platform tool service, which consumes it. Never logged, never in
      # the transcript or an audit detail.
      const :approval_token, T.nilable(String), default: nil
    end

    class ToolInvokeOutput < T::Struct
      include Serializable

      const :status, String
      const :content, String, default: "" # truncated view for the model
      const :content_ref, T.nilable(String), default: nil # blob ref for read_more
      const :total_bytes, Integer, default: 0
      const :decision, T.nilable(PolicyDecision), default: nil
      const :duration_ms, Integer, default: 0
      const :exit_code, T.nilable(Integer), default: nil
      const :credentials_used, T::Array[String], default: []
      const :approval_id, T.nilable(String), default: nil # with AWAITING_APPROVAL
    end

    # ---- sandbox lifecycle ------------------------------------------------------------

    class SandboxStartInput < T::Struct
      include Serializable

      const :run_id, String
      const :plan, RunPlan
      const :bundle_uri, String
      const :task_queue, String
      const :wallclock_seconds, Integer
    end

    class SandboxStartOutput < T::Struct
      include Serializable

      const :sandbox_id, String                   # pod name or local process id
      const :task_queue, String
      const :vault_token_accessor, T.nilable(String), default: nil
      const :mode, String                         # kubernetes | local
    end

    class SandboxStopInput < T::Struct
      include Serializable

      const :run_id, String
      const :sandbox_id, String
      const :vault_token_accessor, T.nilable(String), default: nil
      const :mode, String
    end

    # ---- humans -----------------------------------------------------------------------

    class ApprovalRequest < T::Struct
      include Serializable

      const :id, String
      const :run_id, String
      const :turn, Integer
      const :call, ToolCall
      const :reason, String
      const :credential, T.nilable(String), default: nil
      const :approvers, T::Array[String], default: []
      const :channel, T.nilable(String), default: nil
      const :expires_at, String
      # Why the call escalated (design §16 "Taint"): the untrusted inputs the run read
      # before it, oldest first; empty when the call was not escalated by taint.
      const :tainted_by, T::Array[String], default: []
    end

    class ApprovalDecision < T::Struct
      include Serializable

      const :request_id, String
      const :approved, T::Boolean
      const :approver, String
      const :note, T.nilable(String), default: nil
    end

    class HumanMessage < T::Struct
      include Serializable

      const :from, String
      const :text, String
      const :at, String
    end
  end
end
