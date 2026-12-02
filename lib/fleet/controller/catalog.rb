# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "yaml"
require "fleet/schema/tool_schema"
require "fleet/schema/units"
require "fleet/controller/config"

module Fleet
  module Controller
    # One `tools:` entry of a catalog server, with units parsed.
    class CatalogTool < T::Struct
      const :name, String
      const :risk, String
      const :idempotent, T::Boolean
      const :default_requires_approval, T::Boolean
      const :timeout_seconds, Integer
      const :max_output_bytes, Integer
      const :description, String
      const :input_schema, T::Hash[String, T.untyped]
    end

    class CatalogCredential < T::Struct
      const :engine, String
      const :inject, String
      # An agent may name no credential for it; the server then calls without one.
      const :optional, T::Boolean, default: false
    end

    # A `kind: Tool` catalog entry (design §9.2): one MCP server and its tools.
    class CatalogEntry < T::Struct
      extend T::Sig

      const :name, String
      const :owners, T::Array[String]
      const :description, String
      const :transport, String
      const :command, T::Array[String]
      const :url, T.nilable(String)
      const :env, T::Hash[String, String]
      const :credentials, T::Array[CatalogCredential]
      const :tools, T::Hash[String, CatalogTool]
      const :constraints_schema, T::Hash[String, T::Hash[String, T.untyped]]
      const :contracts, T::Hash[String, T::Hash[String, T.untyped]]
      const :source_path, String
      const :builtin, T::Boolean
      # A platform tool service (ADR-0011): a built-in streamable server, mounted in the
      # control plane at /mcp/<name>, that leases its own credentials with the run's tool
      # token. A team's `tools/` entry never is one, nor is a built-in given an explicit `url`
      # (a deployment pointing it at a server of its own).
      const :service, T::Boolean, default: false

      sig { params(raw: T::Hash[String, T.untyped], source_path: String, builtin: T::Boolean).returns(CatalogEntry) }
      def self.from_hash(raw, source_path:, builtin:)
        meta = raw.fetch("metadata")
        spec = raw.fetch("spec")
        name = meta.fetch("name")
        transport, url = endpoint(spec, name)
        new(
          name: name, owners: meta["owners"] || [], description: meta["description"] || "",
          transport: transport, command: spec["command"] || [], url: url,
          env: spec["env"] || {},
          credentials: credentials_from(spec["credentials"] || []),
          tools: spec.fetch("tools").to_h { |name, t| [name, tool_from_hash(name, t)] },
          constraints_schema: spec["constraints_schema"] || {}, contracts: spec["contracts"] || {},
          source_path: source_path, builtin: builtin,
          service: builtin && transport == "streamable" && spec["url"].nil?
        )
      end

      # Streamable by default, served from the platform MCP host under the entry's name.
      sig { params(spec: T::Hash[String, T.untyped], name: String).returns([String, T.nilable(String)]) }
      def self.endpoint(spec, name)
        transport = spec["transport"] || "streamable"
        url = spec["url"] || (transport == "streamable" ? "#{Config::PLATFORM_MCP_BASE_URL}/#{name}" : nil)
        [transport, url]
      end

      sig { params(list: T::Array[T::Hash[String, T.untyped]]).returns(T::Array[CatalogCredential]) }
      def self.credentials_from(list)
        list.map do |c|
          CatalogCredential.new(engine: c["engine"], inject: c["inject"], optional: c["optional"] == true)
        end
      end

      sig { params(name: String, raw: T::Hash[String, T.untyped]).returns(CatalogTool) }
      def self.tool_from_hash(name, raw)
        risk = raw.fetch("risk")
        CatalogTool.new(
          name: name, risk: risk,
          idempotent: raw.fetch("idempotent", risk == Contracts::Risk::READ),
          default_requires_approval: raw.fetch("default_requires_approval", risk != Contracts::Risk::READ),
          timeout_seconds: Schema::Units.duration_seconds(raw["timeout"] || Config::DEFAULT_TOOL_TIMEOUT_SECONDS),
          max_output_bytes: Schema::Units.bytes(raw["max_output"] || Config::DEFAULT_MAX_OUTPUT_BYTES),
          description: raw["description"] || "Call the #{name} tool.",
          input_schema: raw["input_schema"] || { "type" => "object", "properties" => {} }
        )
      end
    end

    # The tool catalog: platform built-ins under lib/fleet/controller/catalog/*.yaml plus
    # `tools/<name>/tool.yaml` entries from an agents repository. Repo entries may not
    # shadow built-ins.
    class Catalog
      extend T::Sig

      class Error < StandardError; end

      BUILTIN_DIR = T.let(File.expand_path("catalog", __dir__), String)

      sig { returns(T::Hash[String, CatalogEntry]) }
      attr_reader :entries

      sig { params(entries: T::Hash[String, CatalogEntry]).void }
      def initialize(entries = {})
        @entries = entries
      end

      # `repo_root` is the agents repository root containing `tools/`; nil loads built-ins only.
      sig { params(repo_root: T.nilable(String), builtin_dir: String).returns(Catalog) }
      def self.load(repo_root = nil, builtin_dir: BUILTIN_DIR)
        entries = T.let({}, T::Hash[String, CatalogEntry])
        Dir.glob(File.join(builtin_dir, "*.yaml")).each do |path|
          entry = read_entry(path, builtin: true)
          entries[entry.name] = entry
        end
        unless repo_root.nil?
          Dir.glob(File.join(repo_root, "tools", "*", "tool.yaml")).each do |path|
            entry = read_entry(path, builtin: false)
            raise Error, "#{path}: tool #{entry.name} shadows a platform built-in" if entries.key?(entry.name)

            entries[entry.name] = entry
          end
        end
        new(entries)
      end

      # Walks up from an agent directory looking for an agents repo root (a parent with
      # a `tools/` directory), so the CLI can default `--catalog`.
      sig { params(agent_dir: String, levels: Integer).returns(T.nilable(String)) }
      def self.detect_root(agent_dir, levels: 3)
        dir = File.expand_path(agent_dir)
        levels.times do
          dir = File.dirname(dir)
          return dir if File.directory?(File.join(dir, "tools"))
        end
        nil
      end

      sig { params(path: String, builtin: T::Boolean).returns(CatalogEntry) }
      def self.read_entry(path, builtin:)
        raw = YAML.safe_load_file(path, aliases: false)
        errors = Schema::ToolSchema.validate(raw)
        raise Error, "#{path} is not a valid tool entry:\n  #{errors.join("\n  ")}" unless errors.empty?

        entry = CatalogEntry.from_hash(raw, source_path: path, builtin: builtin)
        dir_name = File.basename(File.dirname(path))
        if !builtin && dir_name != entry.name
          raise Error, "#{path}: metadata.name #{entry.name} must match directory tools/#{dir_name}"
        end

        entry
      rescue Psych::Exception => e
        raise Error, "#{path} is not valid YAML: #{e.message}"
      end

      sig { params(name: String).returns(T.nilable(CatalogEntry)) }
      def find(name)
        @entries[name]
      end

      sig { params(name: String).returns(CatalogEntry) }
      def fetch(name)
        @entries.fetch(name) { raise Error, "unknown catalog tool #{name}" }
      end

      sig { returns(T::Array[String]) }
      def names
        @entries.keys.sort
      end
    end
  end
end
