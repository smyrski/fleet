# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "yaml"
require "fleet/contracts"
require "fleet/schema/agent_schema"
require "fleet/schema/front_matter"
require "fleet/schema/units"

module Fleet
  module Schema
    # Raised when agent.yaml cannot be read or does not pass schema validation. Carries the
    # schema errors so `fleet validate` can report them individually.
    class LoadError < StandardError
      extend T::Sig

      sig { returns(T::Array[SchemaError]) }
      attr_reader :errors

      sig { params(message: String, errors: T::Array[SchemaError]).void }
      def initialize(message, errors = [])
        super(message)
        @errors = errors
      end
    end

    # ---- typed views of agent.yaml sections not covered by Contracts ------------------

    class SkillFile < T::Struct
      const :name, String
      const :description, String
      const :path, String        # bundle-relative
      const :source_path, String # absolute
      const :shared, T::Boolean, default: false
    end

    class ScriptConfig < T::Struct
      const :path, String        # bundle-relative, e.g. scripts/crash_signature.py
      const :source_path, String # absolute
      const :timeout_seconds, T.nilable(Integer), default: nil
      const :credentials, T::Array[String], default: []
    end

    class McpToolConfig < T::Struct
      const :ref, String
      const :allow, T.nilable(T::Array[String]), default: nil
      const :constraints, T::Hash[String, T::Hash[String, T.untyped]], default: {}
      const :require_approval, T::Array[String], default: []
      const :policy_exceptions, T::Array[String], default: []
      # Declared credential names this server may receive (design §9.2 credential binding):
      # the list, or the `read` list of a `{read, write}` binding.
      const :credentials, T::Array[String], default: []
      # The `write` list of a `{read, write}` binding (platform tool services, ADR-0011).
      const :write_credentials, T::Array[String], default: []
      # True when the YAML gave `{read, write}` rather than a list.
      const :split, T::Boolean, default: false

      extend T::Sig

      # A `tools.mcp` entry of agent.yaml: `credentials` is a list, or `{read, write}`.
      sig { params(entry: T::Hash[String, T.untyped]).returns(McpToolConfig) }
      def self.from_yaml(entry)
        bound = entry["credentials"] || []
        split = bound.is_a?(Hash)
        new(ref: entry.fetch("ref"), allow: entry["allow"], constraints: entry["constraints"] || {},
            require_approval: entry["require_approval"] || [], policy_exceptions: entry["policy_exceptions"] || [],
            credentials: split ? bound["read"] || [] : bound, write_credentials: split ? bound["write"] || [] : [],
            split: split)
      end

      sig { returns(T::Array[String]) }
      def all_credentials
        (credentials + write_credentials).uniq
      end
    end

    # The `shell` tool: text tools only, never credentials (design §9.3, ADR-0011).
    class CliConfig < T::Struct
      const :commands, T::Array[String], default: []
      const :policy, Contracts::CliPolicy, default: Contracts::CliPolicy.new
    end

    class ToolsConfig < T::Struct
      const :mcp, T::Array[McpToolConfig], default: []
      const :cli, CliConfig, default: CliConfig.new
      const :scripts, T::Array[ScriptConfig], default: []
      const :builtins, T.nilable(T::Array[String]), default: nil
    end

    class TriggerConfig < T::Struct
      const :type, String
      const :config, T::Hash[String, T.untyped], default: {} # every key except type
    end

    class PolicyConfig < T::Struct
      const :flow, Contracts::FlowPolicySpec, default: Contracts::FlowPolicySpec.new
      const :audience, T::Hash[String, T::Array[String]], default: {}
      const :subagent_returns, T::Array[String], default: []
    end

    class OutputConfig < T::Struct
      const :slack_channel, T.nilable(String), default: nil
      const :thread_per_run, T::Boolean, default: true
      const :retain_transcript_seconds, T.nilable(Integer), default: nil
    end

    class MemoryConfig < T::Struct
      const :scope, String, default: "none"
      const :max_entries, Integer, default: 500
    end

    # The typed, file-resolved view of an agent directory: agent.yaml, agent.md and its
    # front matter, skills and scripts. Files are referenced, not required to exist, so the
    # validator can report every missing path instead of the first one.
    class AgentManifest < T::Struct
      extend T::Sig

      const :dir, String
      const :repo_root, T.nilable(String)
      const :agent, Contracts::AgentRef
      const :owners, T::Array[String]
      const :description, String
      const :instructions_path, String
      const :instructions, String
      const :instructions_meta, T::Hash[String, T.untyped]
      const :skills, T::Array[SkillFile]
      const :model, Contracts::ModelSpec
      const :routing, T::Hash[String, T.untyped]
      const :triggers, T::Array[TriggerConfig]
      const :tools, ToolsConfig
      const :credentials, T::Array[Contracts::CredentialSpec]
      const :sandbox, Contracts::SandboxSpec
      const :budget, Contracts::Budget
      const :quotas, Contracts::QuotaSpec
      const :subagents, Contracts::SubagentSpec
      const :approvals, Contracts::ApprovalSpec
      const :policy, PolicyConfig
      const :output, OutputConfig
      const :memory, MemoryConfig
      const :raw, T::Hash[String, T.untyped]

      # `repo_root` is the agents repository root, used to resolve `shared:` skills.
      sig { params(dir: String, repo_root: T.nilable(String)).returns(AgentManifest) }
      def self.load(dir, repo_root: nil)
        dir = File.expand_path(dir)
        raw = read_yaml(File.join(dir, "agent.yaml"))
        errors = AgentSchema.validate(raw)
        raise LoadError.new("agent.yaml failed schema validation", errors) unless errors.empty?

        from_hash(raw, dir: dir, repo_root: repo_root)
      end

      sig { params(path: String).returns(T::Hash[String, T.untyped]) }
      def self.read_yaml(path)
        raise LoadError, "#{path} does not exist" unless File.file?(path)

        data = YAML.safe_load_file(path, aliases: false)
        raise LoadError, "#{path} is not a YAML mapping" unless data.is_a?(Hash)

        data
      rescue Psych::Exception => e
        raise LoadError, "#{path} is not valid YAML: #{e.message}"
      end

      sig { params(raw: T::Hash[String, T.untyped], dir: String, repo_root: T.nilable(String)).returns(AgentManifest) }
      def self.from_hash(raw, dir:, repo_root:)
        meta = raw.fetch("metadata")
        spec = raw.fetch("spec")
        fields = { dir: dir, repo_root: repo_root, raw: raw,
                   agent: Contracts::AgentRef.new(team: meta.fetch("team"), name: meta.fetch("name")),
                   owners: meta["owners"] || [], description: meta["description"] || "",
                   **instruction_fields(spec, dir, repo_root), **tool_fields(spec, dir), **policy_fields(spec) }
        T.unsafe(self).new(**fields)
      end

      sig do
        params(spec: T::Hash[String, T.untyped], dir: String, repo_root: T.nilable(String))
          .returns(T::Hash[Symbol, T.untyped])
      end
      def self.instruction_fields(spec, dir, repo_root)
        instructions_path = spec.fetch("instructions")
        doc = read_instructions(File.join(dir, instructions_path))
        { instructions_path: instructions_path, instructions: doc.body, instructions_meta: doc.meta,
          skills: (spec["skills"] || []).map { |s| skill_file(s, dir, repo_root) } }
      end

      sig { params(spec: T::Hash[String, T.untyped], dir: String).returns(T::Hash[Symbol, T.untyped]) }
      def self.tool_fields(spec, dir)
        cli = cli_config(spec.dig("tools", "cli") || {})
        { model: model_spec(spec.fetch("model")), routing: spec.dig("model", "routing") || {},
          triggers: (spec["triggers"] || []).map { |t| TriggerConfig.new(type: t["type"], config: t.except("type")) },
          tools: tools_config(spec["tools"] || {}, dir, cli),
          credentials: (spec["credentials"] || []).map { |c| credential_spec(c) },
          sandbox: sandbox_spec(spec["sandbox"] || {}, cli.commands) }
      end

      sig { params(spec: T::Hash[String, T.untyped]).returns(T::Hash[Symbol, T.untyped]) }
      def self.policy_fields(spec)
        { budget: budget(spec.fetch("budget")),
          quotas: Contracts::QuotaSpec.from_hash(Money.micros_fields(spec["quotas"] || {})),
          subagents: subagent_spec(spec["subagents"] || {}),
          approvals: approval_spec(spec["approvals"] || {}),
          policy: policy_config(spec["policy"] || {}),
          output: output_config(spec["output"] || {}),
          memory: MemoryConfig.new(**symbolize(spec["memory"] || {})) }
      end

      sig { params(path: String).returns(FrontMatter::Document) }
      def self.read_instructions(path)
        return FrontMatter::Document.new(meta: {}, body: "") unless File.file?(path)

        FrontMatter.parse(File.read(path))
      end

      sig { params(entry: T.untyped, dir: String, repo_root: T.nilable(String)).returns(SkillFile) }
      def self.skill_file(entry, dir, repo_root)
        shared = entry.is_a?(Hash)
        rel = shared ? "skills/shared/#{entry['shared']}.md" : entry
        source = if shared
                   File.join(repo_root || dir, "skills", "#{entry['shared']}.md")
                 else
                   File.join(dir, entry)
                 end
        meta = File.file?(source) ? FrontMatter.parse(File.read(source)).meta : {}
        SkillFile.new(name: (meta["name"] || File.basename(rel, ".md")).to_s,
                      description: meta["description"].to_s, path: rel, source_path: source, shared: shared)
      end

      sig { params(model: T::Hash[String, T.untyped]).returns(Contracts::ModelSpec) }
      def self.model_spec(model)
        params = model["params"] || {}
        Contracts::ModelSpec.new(
          primary: model.fetch("primary"), fallbacks: model["fallbacks"] || [],
          params: Contracts::ModelParams.new(temperature: params["temperature"]&.to_f,
                                             max_output_tokens: params["max_output_tokens"] || 4096)
        )
      end

      sig { params(cli: T::Hash[String, T.untyped]).returns(CliConfig) }
      def self.cli_config(cli)
        CliConfig.new(commands: cli["commands"] || [],
                      policy: Contracts::CliPolicy.new(**symbolize(cli["policy"] || {})))
      end

      sig { params(tools: T::Hash[String, T.untyped], dir: String, cli: CliConfig).returns(ToolsConfig) }
      def self.tools_config(tools, dir, cli)
        ToolsConfig.new(
          mcp: (tools["mcp"] || []).map { |m| McpToolConfig.from_yaml(m) },
          cli: cli,
          scripts: (tools["scripts"] || []).map do |s|
            ScriptConfig.new(path: s.fetch("path"), source_path: File.join(dir, s.fetch("path")),
                             timeout_seconds: s["timeout"].nil? ? nil : Units.duration_seconds(s["timeout"]),
                             credentials: s["credentials"] || [])
          end,
          builtins: tools["builtins"]
        )
      end

      CREDENTIAL_FIELDS = %w[name engine role path target region namespace cluster repos permissions inject].freeze

      sig { params(cred: T::Hash[String, T.untyped]).returns(Contracts::CredentialSpec) }
      def self.credential_spec(cred)
        Contracts::CredentialSpec.from_hash(
          cred.slice(*CREDENTIAL_FIELDS).merge("ttl_seconds" => Units.duration_seconds(cred["ttl"] || "30m"),
                                               "require_approval" => cred["require_approval"] == true)
        )
      end

      sig { params(sandbox: T::Hash[String, T.untyped], cli: T::Array[String]).returns(Contracts::SandboxSpec) }
      def self.sandbox_spec(sandbox, cli)
        res = sandbox["resources"] || {}
        Contracts::SandboxSpec.new(
          cli: cli,
          egress: sandbox.dig("egress", "allow") || [],
          isolation: sandbox["isolation"] || "strong", lifetime: sandbox["lifetime"] || "per_run",
          scratch_bytes: Units.bytes(res["scratch"] || "512Mi"), cpu: res["cpu"] || "1", memory: res["memory"] || "2Gi"
        )
      end

      sig { params(budget: T::Hash[String, T.untyped]).returns(Contracts::Budget) }
      def self.budget(budget)
        Contracts::Budget.new(
          max_usd_micros: Money.parse_usd(budget.fetch("max_usd")), max_turns: budget.fetch("max_turns"),
          max_tool_calls: budget.fetch("max_tool_calls"),
          max_wallclock_seconds: Units.duration_seconds(budget.fetch("max_wallclock")),
          on_exhausted: budget["on_exhausted"] || "summarize_and_stop"
        )
      end

      sig { params(subagents: T::Hash[String, T.untyped]).returns(Contracts::SubagentSpec) }
      def self.subagent_spec(subagents)
        share = subagents["budget_share"]
        # A share is a fraction with at most six decimals, so it parses exactly like dollars:
        # 0.5 is 500_000 parts per million.
        Contracts::SubagentSpec.new(**symbolize(subagents.except("budget_share")),
                                    budget_share_ppm: share.nil? ? 500_000 : Money.parse_usd(share))
      end

      sig { params(approvals: T::Hash[String, T.untyped]).returns(Contracts::ApprovalSpec) }
      def self.approval_spec(approvals)
        Contracts::ApprovalSpec.new(
          approvers: approvals["approvers"] || [], channel: approvals["channel"],
          timeout_seconds: Units.duration_seconds(approvals["timeout"] || "30m"),
          on_timeout: approvals["on_timeout"] || "deny"
        )
      end

      sig { params(policy: T::Hash[String, T.untyped]).returns(PolicyConfig) }
      def self.policy_config(policy)
        PolicyConfig.new(
          flow: Contracts::FlowPolicySpec.new(
            enforcement: policy["enforcement"] || "observe", principal: policy["principal"] || "trigger",
            sanitizers: policy["sanitizers"] || [], authorities: policy["authorities"] || []
          ),
          audience: policy["audience"] || {}, subagent_returns: policy["subagent_returns"] || []
        )
      end

      sig { params(output: T::Hash[String, T.untyped]).returns(OutputConfig) }
      def self.output_config(output)
        slack = output["slack"] || {}
        retain = output["retain_transcript"]
        OutputConfig.new(slack_channel: slack["channel"], thread_per_run: slack.fetch("thread_per_run", true),
                         retain_transcript_seconds: retain.nil? ? nil : Units.duration_seconds(retain))
      end

      sig { params(hash: T::Hash[String, T.untyped]).returns(T::Hash[Symbol, T.untyped]) }
      def self.symbolize(hash)
        hash.transform_keys(&:to_sym)
      end

      # Builtins requested in YAML, or the full default set when the key is absent.
      sig { returns(T::Array[String]) }
      def builtins
        tools.builtins || AgentSchema::BUILTINS
      end
    end
  end
end
