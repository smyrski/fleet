# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/appa_identity"
require "fleet/contracts"
require "fleet/schema/agent_manifest"
require "fleet/controller/appa"
require "fleet/controller/builtins"
require "fleet/controller/catalog"
require "fleet/controller/config"
require "fleet/controller/credential_binding"
require "fleet/controller/prompt"
require "fleet/controller/script_introspector"

module Fleet
  module Controller
    # Turns a loaded agent manifest plus the tool catalog into the RunPlan a run needs
    # (design §9.2 "how the agent's view is built per run", §9.3, §9.4, §9.5).
    # Reference errors (unknown catalog entry, unknown tool) raise; `Validator` reports
    # them first so the CLI never gets here with a broken manifest.
    class Resolver
      extend T::Sig

      class Error < StandardError; end

      UNBUILT_HASH = "sha256:unbuilt"
      WILDCARD = "*"
      # The investigation write-up tool (design §9.7); an agent that has it also gets
      # report_findings, whose findings fill the write-up.
      WRITEUP_TOOL = "notion__create_writeup"

      sig do
        params(manifest: Schema::AgentManifest, catalog: Catalog, introspector: ScriptIntrospector,
               bundle_hash: String).returns(Contracts::RunPlan)
      end
      def self.resolve(manifest, catalog, introspector: ScriptIntrospector.new, bundle_hash: UNBUILT_HASH)
        new(manifest, catalog, introspector).resolve(bundle_hash)
      end

      sig { params(manifest: Schema::AgentManifest, catalog: Catalog, introspector: ScriptIntrospector).void }
      def initialize(manifest, catalog, introspector)
        @manifest = manifest
        @catalog = catalog
        @introspector = introspector
      end

      sig { params(bundle_hash: String).returns(Contracts::RunPlan) }
      def resolve(bundle_hash)
        m = @manifest
        tools, servers = collect_tools
        skills = m.skills.map { |s| Contracts::SkillRef.new(name: s.name, description: s.description, path: s.path) }
        Contracts::RunPlan.new(
          agent: m.agent, bundle_hash: bundle_hash, system_prompt: Prompt.build(m), skills: skills,
          model: m.model, tools: tools, mcp_servers: servers, cli_policy: m.tools.cli.policy,
          credentials: m.credentials, sandbox: m.sandbox, budget: m.budget,
          quotas: quotas, approvals: m.approvals,
          subagents: m.subagents, flow_policy: m.policy.flow, taint: Appa.taint(tools, @catalog),
          output_channel: m.output.slack_channel, description: description, owners: m.owners
        )
      end

      # What the agent is for, as the catalog shows it: `metadata.description`, else the
      # `summary` in agent.md's front matter (design §5.2).
      sig { returns(String) }
      def description
        text = @manifest.description.strip
        text.empty? ? @manifest.instructions_meta["summary"].to_s.strip : text
      end

      # `spec.quotas` as the gateway reserves against it (design §13).
      sig { returns(Contracts::QuotaSpec) }
      def quotas
        @manifest.quotas
      end

      # Tools in the order the model sees them: MCP, shell, scripts, builtins; plus the
      # server specs the sandbox must start or connect to.
      sig { returns([T::Array[Contracts::ToolSchema], T::Array[Contracts::McpServerSpec]]) }
      def collect_tools
        m = @manifest
        tools, servers = collect_mcp
        tools << shell_tool unless m.tools.cli.commands.empty?
        unless m.tools.scripts.empty?
          tools.concat(script_tools)
          servers << scripts_server
        end
        subagents = m.subagents
        tools.concat(Builtins.schemas(m.builtins, subagents_enabled: subagents.enabled, allowed: subagents.allowed,
                                                  writeup: tools.any? { |t| t.name == WRITEUP_TOOL }))
        tools << remedy_tool if m.policy.flow.enforcement == "enforce"
        [tools, servers]
      end

      # OpenAPPA's reserved remedy tool (ADR-0008): under enforcement a blocked call comes
      # back with offers, and the model executes the one it chooses through this tool. The
      # sandbox runs it against the runtime (Fleet::Sandbox::Appa::Client#execute_remedy);
      # an observing agent is never blocked, so it gets no such tool.
      sig { returns(Contracts::ToolSchema) }
      def remedy_tool
        Contracts::ToolSchema.new(
          name: AppaIdentity::REMEDY_TOOL,
          description: "Execute one remedy plan that a policy denial offered, by its exact offer id. A plan may " \
                       "accept a narrower label, run a sanitizer, or ask a person for approval (the call then " \
                       "waits for the decision). After it succeeds, call the blocked tool again with exactly the " \
                       "arguments the reply gives.",
          input_schema: { "type" => "object",
                          "properties" => { "offer_id" => { "type" => "string",
                                                            "description" => "The offer id quoted in the denial." } },
                          "required" => ["offer_id"], "additionalProperties" => false },
          risk: Contracts::Risk::READ, idempotent: false, timeout_seconds: AppaIdentity::REMEDY_TIMEOUT_SECONDS,
          source: AppaIdentity::REMEDY_SOURCE
        )
      end

      sig { returns([T::Array[Contracts::ToolSchema], T::Array[Contracts::McpServerSpec]]) }
      def collect_mcp
        tools = T.let([], T::Array[Contracts::ToolSchema])
        servers = T.let([], T::Array[Contracts::McpServerSpec])
        @manifest.tools.mcp.each do |config|
          entry = @catalog.find(config.ref) or raise Error, "unknown catalog tool #{config.ref}"
          tools.concat(mcp_tools(entry, config))
          servers << mcp_server(entry, config)
        end
        [tools, servers]
      end

      # ---- MCP ------------------------------------------------------------------------

      sig { params(entry: CatalogEntry, config: Schema::McpToolConfig).returns(T::Array[Contracts::ToolSchema]) }
      def mcp_tools(entry, config)
        names = config.allow || entry.tools.keys
        names.map do |name|
          tool = entry.tools[name] or raise Error, "#{entry.name} has no tool #{name}"
          schema, pinned = apply_constraints(tool.input_schema, constraints_for(config, name))
          Contracts::ToolSchema.new(
            name: "#{entry.name}__#{name}", description: tool.description, input_schema: schema,
            risk: tool.risk, requires_approval: requires_approval?(tool, config), idempotent: tool.idempotent,
            timeout_seconds: tool.timeout_seconds, max_output_bytes: tool.max_output_bytes,
            source: "mcp", server: entry.name, pinned_arguments: pinned
          )
        end
      end

      sig { params(config: Schema::McpToolConfig, name: String).returns(T::Hash[String, T.untyped]) }
      def constraints_for(config, name)
        (config.constraints[WILDCARD] || {}).merge(config.constraints[name] || {})
      end

      # Scalars are pinned: removed from the schema and injected on every call. Arrays
      # become an enum on the parameter the model still fills in (on its items, for an array
      # parameter such as a list of labels).
      sig do
        params(input_schema: T::Hash[String, T.untyped], constraints: T::Hash[String, T.untyped])
          .returns([T::Hash[String, T.untyped], T::Hash[String, T.untyped]])
      end
      def apply_constraints(input_schema, constraints)
        schema = T.cast(Marshal.load(Marshal.dump(input_schema)), T::Hash[String, T.untyped])
        pinned = T.let({}, T::Hash[String, T.untyped])
        return [schema, pinned] if constraints.empty?

        properties = (schema["properties"] ||= {})
        constraints.each do |param, value|
          if value.is_a?(Array)
            properties[param] = enum(properties[param] || { "type" => "string" }, value)
          else
            properties.delete(param)
            schema["required"] = (schema["required"] || []) - [param]
            pinned[param] = value
          end
        end
        schema.delete("required") if schema["required"] == []
        [schema, pinned]
      end

      sig { params(property: T::Hash[String, T.untyped], values: T::Array[T.untyped]).returns(T::Hash[String, T.untyped]) }
      def enum(property, values)
        return property.merge("enum" => values) unless property["type"] == "array"

        items = property["items"].is_a?(Hash) ? property["items"] : {}
        property.merge("items" => items.merge("enum" => values))
      end

      # Destructive tools always need approval. Write tools do by catalog default unless the
      # agent lists them under policy_exceptions; `require_approval` forces it for any tool.
      sig { params(tool: CatalogTool, config: Schema::McpToolConfig).returns(T::Boolean) }
      def requires_approval?(tool, config)
        return true if tool.risk == Contracts::Risk::DESTRUCTIVE || config.require_approval.include?(tool.name)
        return false if config.policy_exceptions.include?(tool.name)

        tool.default_requires_approval
      end

      # A server gets exactly the credentials the agent names for it (CredentialBinding);
      # a missing or ambiguous binding raises rather than guessing by engine. A platform tool
      # service leases its credentials itself (ADR-0011), so its env carries no placeholder;
      # any other server's inject variables hold its bound credential's placeholder, which the
      # sandbox fills (ADR-0010).
      sig { params(entry: CatalogEntry, config: Schema::McpToolConfig).returns(Contracts::McpServerSpec) }
      def mcp_server(entry, config)
        binding = CredentialBinding.bind(entry, config, @manifest.credentials)
        raise Error, "#{entry.name}: #{binding.errors.join('; ')}" unless binding.ok?

        Contracts::McpServerSpec.new(name: entry.name, transport: entry.transport, command: entry.command,
                                     url: entry.url, env: server_env(entry, binding),
                                     credentials: binding.bindings.map { |b| b.credential.name },
                                     write_credentials: binding.write_bindings.map { |b| b.credential.name },
                                     service: entry.service)
      end

      sig { params(entry: CatalogEntry, binding: CredentialBinding).returns(T::Hash[String, String]) }
      def server_env(entry, binding)
        env = entry.env.dup
        return env if entry.service

        binding.bindings.each { |b| env[b.need.inject] = Contracts::CredentialRef.placeholder(b.credential.name) }
        env
      end

      # ---- shell ----------------------------------------------------------------------

      # Text work on tool output (ADR-0011): no credentials, no operational CLIs.
      sig { returns(Contracts::ToolSchema) }
      def shell_tool
        cli = @manifest.tools.cli
        Contracts::ToolSchema.new(
          name: "shell",
          description: "Run one command line of text tools in the sandbox, for example to filter or reshape " \
                       "another tool's output. Available commands: #{cli.commands.join(', ')}. The shell has " \
                       "no credentials and reaches no service. Commands are matched against the agent's allow, " \
                       "require-approval and deny policy; anything unmatched is denied. Pipes are allowed and " \
                       "each segment is checked.",
          input_schema: { "type" => "object", "properties" => { "command" => { "type" => "string" } },
                          "required" => ["command"], "additionalProperties" => false },
          risk: Contracts::Risk::WRITE, requires_approval: false, idempotent: false,
          timeout_seconds: Config::SHELL_TIMEOUT_SECONDS, max_output_bytes: Config::SHELL_MAX_OUTPUT_BYTES,
          source: "shell"
        )
      end

      # ---- scripts --------------------------------------------------------------------

      sig { returns(T::Array[Contracts::ToolSchema]) }
      def script_tools
        @manifest.tools.scripts.flat_map do |script|
          @introspector.introspect(script.source_path).map do |t|
            Contracts::ToolSchema.new(
              name: "scripts__#{t.name}", description: t.description, input_schema: t.input_schema,
              risk: Contracts::Risk::READ, idempotent: true,
              timeout_seconds: script.timeout_seconds || Config::SCRIPT_TIMEOUT_SECONDS,
              source: "scripts", server: "scripts"
            )
          end
        end
      end

      # The per-agent scripts server runs inside the sandbox pod over streamable HTTP;
      # `command` is how the sandbox (or local dev) starts it.
      sig { returns(Contracts::McpServerSpec) }
      def scripts_server
        Contracts::McpServerSpec.new(
          name: "scripts", transport: "streamable", url: Config::SCRIPTS_MCP_URL,
          command: ["fleet-scripts-server", Config::BUNDLE_ROOT],
          credentials: @manifest.tools.scripts.flat_map(&:credentials).uniq
        )
      end
    end
  end
end
