# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/model_config"

module Fleet
  module Controller
    # Platform-wide limits and defaults applied by `fleet validate` and the resolver.
    # Phase 1 keeps these as constants; per-team overrides come with the OPA policies.
    module Config
      extend T::Sig

      MAX_USD_MICROS = 50_000_000 # $50 per run
      MAX_TURNS = 500
      MAX_TOOL_CALLS = 2000
      MAX_WALLCLOCK_SECONDS = 86_400
      MAX_SUBAGENT_DEPTH = 3

      INSTRUCTIONS_MAX_BYTES = 65_536

      # Where the sandbox extracts the bundle; the scripts MCP server reads it from there.
      BUNDLE_ROOT = "/bundle"

      # Platform MCP servers are reachable over streamable HTTP at <base>/<name>; the
      # per-agent scripts server runs inside the sandbox pod. Catalog `command` entries
      # remain as the stdio fallback for local development.
      PLATFORM_MCP_BASE_URL = "http://fleet-platform.fleet.svc.cluster.local/mcp"
      SCRIPTS_MCP_URL = "http://127.0.0.1:18790/mcp"

      DEFAULT_TOOL_TIMEOUT_SECONDS = 60
      DEFAULT_MAX_OUTPUT_BYTES = 32_768
      SHELL_TIMEOUT_SECONDS = 120
      SHELL_MAX_OUTPUT_BYTES = 262_144
      SCRIPT_TIMEOUT_SECONDS = 60

      # Patterns that must never appear in agent.md or agent.yaml.
      SECRET_PATTERNS = T.let({
        "OpenAI/Anthropic style API key" => /\bsk-[A-Za-z0-9_-]{16,}\b/,
        "AWS access key id" => /\bAKIA[0-9A-Z]{16}\b/,
        "GitHub token" => /\bgh[pousr]_[A-Za-z0-9]{20,}\b/,
        "Slack token" => /\bxox[baprs]-[A-Za-z0-9-]{10,}\b/,
        "private key block" => /-----BEGIN [A-Z ]*PRIVATE KEY-----/
      }.freeze, T::Hash[String, Regexp])

      # Model aliases, providers and their tool support come from the platform model config
      # (design §11.2), the same file the brain's router reads.
      sig { params(model: String, models: ModelConfig).returns(T::Boolean) }
      def self.model_supports_tools?(model, models: ModelConfig.default)
        models.supports_tools?(model)
      end
    end
  end
end
