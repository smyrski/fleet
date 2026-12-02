# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "toml-rb"
require "yaml"
require "fleet/contracts"
require "fleet/appa_identity"
require "fleet/schema/agent_manifest"
require "fleet/controller/builtins"
require "fleet/controller/catalog"

module Fleet
  module Controller
    # Generates the OpenAPPA policy (`appa.toml`) for one agent version from the resolved
    # plan, the agent's `policy:` block, the catalog contracts and the platform policy
    # under policies/appa/ (design §9.6, ADR-0008). The output is self-contained: the
    # sidecar is started with this one file, so the platform trust chain, the definitions
    # of the sanitizers and authorities the agent names, and their `[externals]` bindings
    # are copied in here rather than included at runtime.
    #
    # Every tool the model can see gets a `[[policy.tool]]` entry, named by its canonical
    # id (Fleet::AppaIdentity: `mcp/<server>/<tool>`, `host/kagent/<name>`), with an
    # explicit `delta`, `requires` and `effects`: MCP tools from their catalog contract,
    # `shell`, script tools and built-ins from policies/appa/contracts.yaml. A tool with no
    # contract raises, because only contracted tools may reach the model.
    #
    # Verified against OpenAPPA v0.38.1 (appa-policy/src/raw.rs, every table
    # deny_unknown_fields): `[policy]` takes only version, trust_chain, boundary, tool,
    # authority, sanitizer, annotator, audience, limits and deployment, and a tool only
    # name, server, description, tags, delta, forwards, requires, effects, parameters and
    # annotator. The agent's `enforcement` (client side, Fleet::Sandbox::Appa::Client),
    # `principal`, `audience` and `subagent_returns` therefore have no place here; see
    # ADR-0008's appendix for what each would need.
    module Appa
      extend T::Sig

      class Error < StandardError; end

      VERSION = 2
      POLICY_DIR = T.let(File.expand_path("../../../policies/appa", __dir__), String)
      OUTWARD_EFFECTS = %w[mutate egress].freeze
      CONTRACT_KEYS = %w[delta requires effects].freeze
      # Keys a contract may carry into `[[policy.tool]]`. An argument selector is part of
      # the name upstream (`mcp/x/tool(arg:pattern)`), not a key.
      TOOL_KEYS = %w[delta forwards requires effects].freeze
      PLATFORM_POLICY_KEYS = %w[version trust_chain deployment].freeze
      EXTERNALS_KEYS = T.let({ "sanitizer" => "sanitizers", "authority" => "authorities" }.freeze,
                             T::Hash[String, String])

      Doc = T.type_alias { T::Hash[String, T.untyped] }

      # The platform policy directory: platform.toml (trust chain, sanitizer and authority
      # definitions, externals bindings) and contracts.yaml (non-catalog tool contracts).
      class Platform < T::Struct
        extend T::Sig

        const :policy, T::Hash[String, T.untyped]
        const :externals, T::Hash[String, T.untyped]
        const :contracts, T::Hash[String, T::Hash[String, T.untyped]]

        sig { params(dir: String).returns(Platform) }
        def self.load(dir = POLICY_DIR)
          toml = TomlRB.load_file(File.join(dir, "platform.toml"))
          contracts = YAML.safe_load_file(File.join(dir, "contracts.yaml"), aliases: false)
          new(policy: toml.fetch("policy"), externals: toml.fetch("externals"),
              contracts: contracts.fetch("contracts"))
        rescue TomlRB::ParseError, Psych::Exception, KeyError, Errno::ENOENT => e
          raise Error, "platform OpenAPPA policy in #{dir} is unreadable: #{e.message}"
        end

        # `kind` is "sanitizer" or "authority".
        sig { params(kind: String, name: String).returns(T.nilable(T::Hash[String, T.untyped])) }
        def definition(kind, name)
          (policy[kind] || []).find { |d| d["name"] == name }
        end

        sig { params(kind: String, name: String).returns(T.nilable(T::Hash[String, T.untyped])) }
        def external(kind, name)
          externals.dig(EXTERNALS_KEYS.fetch(kind), name)
        end
      end

      sig do
        params(plan: Contracts::RunPlan, manifest: Schema::AgentManifest, catalog: Catalog, platform: Platform)
          .returns(String)
      end
      def self.generate(plan, manifest, catalog, platform: Platform.load)
        TomlRB.dump(document(plan, manifest, catalog, platform))
      end

      sig do
        params(plan: Contracts::RunPlan, manifest: Schema::AgentManifest, catalog: Catalog, platform: Platform)
          .returns(Doc)
      end
      def self.document(plan, manifest, catalog, platform)
        flow = manifest.policy.flow
        policy = policy(plan, catalog, platform)
        { "sanitizer" => remedies(platform, "sanitizer", flow.sanitizers),
          "authority" => remedies(platform, "authority", flow.authorities) }.each do |kind, defs|
          policy[kind] = defs unless defs.empty?
        end
        { "policy" => policy, "externals" => externals(platform, flow.sanitizers, flow.authorities) }
      end

      sig { params(plan: Contracts::RunPlan, catalog: Catalog, platform: Platform).returns(Doc) }
      def self.policy(plan, catalog, platform)
        # The remedy tool is the runtime's own and needs no entry.
        tools = plan.tools.reject { |t| t.source == AppaIdentity::REMEDY_SOURCE }.map { |t| tool_entry(t, catalog, platform) }
        base = platform.policy.slice(*PLATFORM_POLICY_KEYS).merge("version" => VERSION)
        # The sandbox can withhold any tool result, which is what a `tool_output` sanitizer
        # needs declared (contracts.md "Deployment coverage").
        deployment = (base["deployment"] || {}).merge("confined_results" => tools.map { |t| t["name"] })
        base.merge("deployment" => deployment, "tool" => tools)
      end

      # The platform definitions of the named remedies; an unknown name raises.
      sig { params(platform: Platform, kind: String, names: T::Array[String]).returns(T::Array[Doc]) }
      def self.remedies(platform, kind, names)
        names.map do |name|
          platform.definition(kind, name) or raise Error, "#{kind} #{name} is not defined in policies/appa"
        end
      end

      # `[externals]` restricted to the bindings of the remedies this agent may be offered.
      sig do
        params(platform: Platform, sanitizers: T::Array[String], authorities: T::Array[String]).returns(Doc)
      end
      def self.externals(platform, sanitizers, authorities)
        out = platform.externals.reject { |_, v| v.is_a?(Hash) }
        { "sanitizer" => sanitizers, "authority" => authorities }.each do |kind, names|
          bound = names.to_h do |name|
            [name, platform.external(kind, name) || raise(Error, "#{kind} #{name} has no [externals] binding")]
          end
          out[EXTERNALS_KEYS.fetch(kind)] = bound unless bound.empty?
        end
        out
      end

      sig { params(tool: Contracts::ToolSchema, catalog: Catalog, platform: Platform).returns(Doc) }
      def self.tool_entry(tool, catalog, platform)
        contract = contract_for(tool, catalog, platform)
        entry = {
          "name" => AppaIdentity.canonical(tool),
          "delta" => contract["delta"] || {}, "requires" => contract["requires"] || {},
          "effects" => contract["effects"] || (tool.risk == Contracts::Risk::READ ? [] : ["mutate"])
        }
        entry["forwards"] = contract["forwards"] if contract.key?("forwards")
        entry
      end

      sig { params(tool: Contracts::ToolSchema, catalog: Catalog, platform: Platform).returns(Doc) }
      def self.contract_for(tool, catalog, platform)
        contract_or_nil(tool, catalog, platform) or raise Error, "tool #{tool.name} has no OpenAPPA contract"
      end

      sig { params(tool: Contracts::ToolSchema, catalog: Catalog, platform: Platform).returns(T.nilable(Doc)) }
      def self.contract_or_nil(tool, catalog, platform)
        case tool.source
        when "mcp" then catalog_contract(tool, catalog)
        when "builtin" then platform.contracts[tool.name]
        else platform.contracts[tool.source] # shell, scripts
        end
      end

      # The trust half of the same contracts, for the workflow's and the gateway's taint
      # escalation (Fleet::Taint, design §16): which tools lower the run's trust and which
      # need a rank. A tool with no contract is skipped here; `fleet validate` reports it
      # and generate refuses it. A built-in may not need a rank: built-ins run in the
      # workflow, which raises no approval for one, and the runtime never sees them.
      sig do
        params(tools: T::Array[Contracts::ToolSchema], catalog: Catalog, platform: Platform)
          .returns(Contracts::TaintSpec)
      end
      def self.taint(tools, catalog, platform: Platform.load)
        lowers = T.let({}, T::Hash[String, String])
        requires = T.let({}, T::Hash[String, String])
        tools.each do |tool|
          contract = contract_or_nil(tool, catalog, platform) or next
          lowered = contract.dig("delta", "trust")
          required = contract.dig("requires", "trust")
          lowers[tool.name] = lowered if lowered
          # The subagent built-ins are the exception: the parent's runtime checks them
          # (tool.builtin_call), and the workflow passes the parent's taint to the child
          # instead of escalating the spawn (design §12), so their rank stays the runtime's.
          next if required.nil? || Builtins::SUBAGENT_TOOLS.include?(tool.name)
          raise Error, "built-in #{tool.name} cannot require trust" if tool.source == "builtin"

          requires[tool.name] = required
        end
        Contracts::TaintSpec.new(trust_chain: platform.policy.fetch("trust_chain", []), lowers: lowers,
                                 requires: requires, start: start(platform))
      end

      # The rank every run starts at: the trust of the platform's starting label (ADR-0012),
      # which must be a rank of the chain.
      sig { params(platform: Platform).returns(T.nilable(String)) }
      def self.start(platform)
        rank = platform.policy.dig("deployment", "starting_label", "trust")
        return rank if rank.nil? || platform.policy.fetch("trust_chain", []).include?(rank)

        raise Error, "starting_label trust #{rank} is not in the trust chain"
      end

      sig { params(tool: Contracts::ToolSchema, catalog: Catalog).returns(T.nilable(Doc)) }
      def self.catalog_contract(tool, catalog)
        server = T.must(tool.server)
        catalog.find(server)&.contracts&.[](tool.name.delete_prefix("#{server}__"))
      end

      # Contract problems `fleet validate` reports: a missing or unknown key (upstream refuses
      # unknown keys), or a write tool whose effects record nothing outward, so the run's
      # effect history would not show the write.
      sig { params(contract: Doc, risk: String).returns(T::Array[String]) }
      def self.contract_problems(contract, risk)
        problems = (CONTRACT_KEYS - contract.keys).map { |k| "missing #{k}" }
        problems.concat((contract.keys - TOOL_KEYS).map { |k| "unknown key #{k}" })
        effects = contract["effects"] || []
        if risk != Contracts::Risk::READ && !effects.intersect?(OUTWARD_EFFECTS)
          problems << "#{risk} tool must record a #{OUTWARD_EFFECTS.join(' or ')} effect"
        end
        problems
      end
    end
  end
end
