# typed: false
# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require "yaml"
require "fleet"

# Builders for agent directories and agents-repo roots used by the schema and controller
# specs. `FULL_AGENT` exercises every optional section; `MINIMAL_AGENT` only the required
# ones. Both validate cleanly against the built-in catalog with `FakeIntrospector`.
module AgentFixture
  module_function

  EXAMPLE_DIR = File.expand_path("../../examples/k8s-alert-triage", __dir__)

  MINIMAL_AGENT = {
    "apiVersion" => "fleet/v1", "kind" => "Agent",
    "metadata" => { "name" => "minimal", "team" => "payments" },
    "spec" => {
      "instructions" => "agent.md",
      "model" => { "primary" => "default-smart" },
      "budget" => { "max_usd" => 1.0, "max_turns" => 5, "max_tool_calls" => 10, "max_wallclock" => "10m" }
    }
  }.freeze

  FULL_AGENT = {
    "apiVersion" => "fleet/v1", "kind" => "Agent",
    "metadata" => { "name" => "full", "team" => "payments", "owners" => ["@payments-oncall"],
                    "description" => "Everything on.", "rollout" => "canary" },
    "spec" => {
      "instructions" => "agent.md",
      "skills" => ["skills/one.md", { "shared" => "kubernetes-basics" }],
      "model" => { "primary" => "default-smart", "fallbacks" => ["anthropic/claude-sonnet-5-5"],
                   "params" => { "temperature" => 0.2, "max_output_tokens" => 2048 },
                   "routing" => { "cheap_turns_after" => 20, "cheap_model" => "default-fast" } },
      "triggers" => [
        { "type" => "alertmanager", "match" => { "labels" => { "namespace" => "payments" } },
          "dedupe_key" => "{{ alert.fingerprint }}", "on_resolve" => "signal",
          "concurrency" => { "policy" => "dedupe", "max_parallel" => 5 } },
        { "type" => "slack", "mention" => "triage", "channels" => ["#payments-oncall"] },
        { "type" => "schedule", "cron" => "0 8 * * 1-5", "timezone" => "UTC", "input" => { "mode" => "daily" } },
        { "type" => "database", "credential" => "payments-db-ro",
          "target" => "postgres://replica.internal:5432/payments",
          "query" => "SELECT id FROM retries WHERE failed_at > :cursor ORDER BY failed_at LIMIT 500",
          "cursor" => { "column" => "failed_at", "initial" => "now" }, "interval" => "1m", "mode" => "per_row",
          "dedupe_key" => "{{ row.id }}" },
        { "type" => "api", "allowed_callers" => ["team:payments"] }
      ],
      "tools" => {
        "mcp" => [{ "ref" => "loki", "allow" => %w[query label_values],
                    "constraints" => { "query" => { "tenant" => "payments" }, "*" => { "tenant" => "payments" } },
                    "require_approval" => ["label_values"], "policy_exceptions" => [],
                    "credentials" => ["loki-token"] },
                  { "ref" => "notion", "allow" => %w[search create_writeup],
                    "constraints" => { "create_writeup" => { "template" => %w[incident postmortem] } },
                    "credentials" => ["notion-token"] }],
        "cli" => { "commands" => %w[jq grep],
                   "policy" => { "allow" => ["^jq "], "require_approval" => ["^grep -r "],
                                 "deny" => ["^jq .*--rawfile"] } },
        "scripts" => [{ "path" => "scripts/one.py" },
                      { "path" => "scripts/two.rb", "timeout" => "30s", "credentials" => ["github-app"] }],
        "builtins" => %w[ask_human post_message load_skill read_more remember recall spawn_subagent finish]
      },
      "credentials" => [
        { "name" => "k8s-ro", "engine" => "kubernetes", "role" => "ro", "namespace" => "payments", "ttl" => "30m" },
        { "name" => "k8s-rollback", "engine" => "kubernetes", "role" => "rollback", "namespace" => "payments",
          "ttl" => "10m", "require_approval" => true },
        { "name" => "github-app", "engine" => "github", "repos" => ["org/x"], "permissions" => { "contents" => "read" },
          "inject" => { "GITHUB_TOKEN" => "token" } },
        { "name" => "loki-token", "engine" => "kv", "path" => "secret/loki" },
        { "name" => "notion-token", "engine" => "kv", "path" => "secret/notion" },
        { "name" => "payments-db-ro", "engine" => "database", "role" => "ro", "ttl" => "15m" }
      ],
      "sandbox" => { "resources" => { "cpu" => "2", "memory" => "4Gi", "scratch" => "1Gi" },
                     "egress" => { "allow" => ["loki.internal:443"] }, "lifetime" => "per_step",
                     "isolation" => "standard" },
      "budget" => { "max_usd" => 5.0, "max_turns" => 60, "max_tool_calls" => 150, "max_wallclock" => "2h",
                    "on_exhausted" => "stop" },
      "quotas" => { "daily_usd" => 200, "monthly_usd" => 3000 },
      "subagents" => { "enabled" => true, "max_depth" => 2, "max_concurrent" => 3, "max_total" => 10,
                       "allowed" => ["log-digger"], "budget_share" => 1 },
      "approvals" => { "approvers" => ["@payments-oncall"], "channel" => "#payments-oncall", "timeout" => "30m",
                       "on_timeout" => "deny" },
      "policy" => { "enforcement" => "enforce", "principal" => "team",
                    "audience" => { "internal" => ["@slack:channel/#payments-oncall"] },
                    "sanitizers" => ["redact-secrets"], "authorities" => ["fleet-approval"],
                    "subagent_returns" => ["check"] },
      "output" => { "slack" => { "channel" => "#payments-oncall", "thread_per_run" => false },
                    "retain_transcript" => "90d" },
      "memory" => { "scope" => "team", "max_entries" => 100 }
    }
  }.freeze

  # A github credential for specs that bind the team `forge` tool on MINIMAL_AGENT.
  GITHUB_CREDENTIAL = { "name" => "gh", "engine" => "github", "repos" => ["org/x"],
                        "permissions" => { "contents" => "read" } }.freeze

  AGENT_MD = "---\nname: full\nsummary: Test agent.\n---\n\nYou triage things.\n\n## Procedure\n1. Look.\n"
  SKILL_MD = "---\nname: one\ndescription: The first skill.\n---\n\n# One\n"

  # Writes an agent directory. `yaml` is the agent.yaml hash; `instructions` the agent.md
  # text (nil skips the file); `files` extra bundle-relative files to create.
  def write_agent(dir, yaml: FULL_AGENT, instructions: AGENT_MD, files: default_files(yaml))
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "agent.yaml"), yaml.to_yaml)
    File.write(File.join(dir, "agent.md"), instructions) unless instructions.nil?
    files.each do |rel, content|
      path = File.join(dir, rel)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, content)
    end
    dir
  end

  def default_files(yaml)
    files = {}
    (yaml.dig("spec", "skills") || []).each { |s| files[s] = SKILL_MD if s.is_a?(String) }
    (yaml.dig("spec", "tools", "scripts") || []).each { |s| files[s["path"]] = "# script\n" }
    files
  end

  # An agents repo root with one shared skill and one team tool entry.
  def write_repo_root(root, tool_yaml: TEAM_TOOL, tool_name: "forge")
    FileUtils.mkdir_p(File.join(root, "skills"))
    File.write(File.join(root, "skills", "kubernetes-basics.md"),
               "---\nname: kubernetes-basics\ndescription: Shared k8s basics.\n---\n\nBasics.\n")
    unless tool_yaml.nil?
      FileUtils.mkdir_p(File.join(root, "tools", tool_name))
      File.write(File.join(root, "tools", tool_name, "tool.yaml"),
                 tool_yaml.is_a?(String) ? tool_yaml : tool_yaml.to_yaml)
    end
    root
  end

  TEAM_TOOL = {
    "apiVersion" => "fleet/v1", "kind" => "Tool",
    "metadata" => { "name" => "forge", "owners" => ["@platform"] },
    "spec" => {
      "transport" => "stdio", "command" => ["fleet-mcp-forge"],
      "env" => { "GITHUB_API" => "https://api.github.com" },
      "credentials" => [{ "engine" => "github", "inject" => "GITHUB_TOKEN" }],
      "tools" => {
        "get_pr" => { "risk" => "read" },
        "merge_pr" => { "risk" => "write", "idempotent" => false, "default_requires_approval" => false,
                        "timeout" => "30s", "max_output" => "64KB", "description" => "Merge a PR",
                        "input_schema" => { "type" => "object", "properties" => { "number" => { "type" => "integer" } },
                                            "required" => ["number"] } },
        "delete_branch" => { "risk" => "destructive" },
        "uncontracted" => { "risk" => "read" }
      },
      "constraints_schema" => { "repo" => { "type" => "string" } },
      "contracts" => {
        "get_pr" => { "delta" => { "audience" => ["internal"] }, "requires" => {},
                      "forwards" => { "audience" => ["internal"] } },
        "merge_pr" => { "requires" => { "effects" => { "excludes" => ["egress"] } }, "effects" => ["mutate"] },
        "delete_branch" => { "effects" => ["mutate"] }
      }
    }
  }.freeze

  def tmpdir
    Dir.mktmpdir("fleet-spec")
  end

  # Replaces the subprocess introspector. Returns one tool per script named after the
  # file unless `tools_for` is given; `failures` maps a basename to an error message.
  class FakeIntrospector < Fleet::Controller::ScriptIntrospector
    attr_reader :calls

    def initialize(tools_for: nil, failures: {})
      super()
      @tools_for = tools_for
      @failures = failures
      @calls = []
    end

    def introspect(path)
      @calls << path
      base = File.basename(path, ".*")
      raise Error, "#{path}: #{@failures[base]}" if @failures.key?(base)
      return @tools_for.call(path) unless @tools_for.nil?

      [ScriptTool.new(name: base, description: "Fake #{base}.",
                      input_schema: { "type" => "object", "properties" => { "x" => { "type" => "string" } } })]
    end
  end
end
