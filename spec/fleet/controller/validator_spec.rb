# typed: false
# frozen_string_literal: true

require "fleet/controller"
require "support/agent_fixture"

RSpec.describe Fleet::Controller::Validator do
  let(:root) { AgentFixture.write_repo_root(AgentFixture.tmpdir) }
  let(:catalog) { Fleet::Controller::Catalog.load(root) }
  let(:introspector) { AgentFixture::FakeIntrospector.new }

  after { FileUtils.rm_rf(root) }

  define_method(:full_yaml) do
    Marshal.load(Marshal.dump(AgentFixture::FULL_AGENT))
  end

  define_method(:validate) do |yaml = full_yaml, instructions: AgentFixture::AGENT_MD, name: "a",
                               files: AgentFixture.default_files(yaml), introspector: self.introspector|
    dir = AgentFixture.write_agent(File.join(root, "agents", name), yaml: yaml, instructions: instructions,
                                                                    files: files)
    described_class.validate(dir, catalog, introspector: introspector, repo_root: root)
  end

  define_method(:errors) do |*args, **opts|
    validate(*args, **opts).errors.map(&:to_s)
  end

  it "passes the full fixture and the example agent" do
    result = validate
    expect(result.errors).to eq([])
    expect(result.ok?).to be(true)
    expect(result.agent).to eq("payments/full")
    expect(result.summary.tools).to include("loki__query", "scripts__one")
    expect(result.plan).to be_a(Fleet::Contracts::RunPlan)
    expect(result.to_h["ok"]).to be(true)
    expect(result.to_h["summary"]["agent"]).to eq("payments/full")

    example = described_class.validate(AgentFixture::EXAMPLE_DIR, Fleet::Controller::Catalog.load,
                                       introspector: introspector)
    expect(example.errors).to eq([])
    expect(example.warnings.map(&:path)).to eq(["#/spec/policy/enforcement"])
    expect(example.summary.tools).to include("scripts__crash_signature", "scripts__deploy_window", "shell")
  end

  describe "schema and load failures" do
    it "reports schema errors individually and stops" do
      yaml = full_yaml
      yaml["spec"]["budget"]["max_turns"] = "sixty"
      result = validate(yaml)
      expect(result.errors.map(&:path)).to eq(["#/spec/budget/max_turns"])
      expect(result.agent).to be_nil
      expect(result.summary).to be_nil
      expect(result.to_h["summary"]).to be_nil
    end

    it "reports a missing agent.yaml as a single error" do
      result = described_class.validate(File.join(root, "missing"), catalog, introspector: introspector)
      expect(result.errors.map(&:path)).to eq(["agent.yaml"])
      expect(result.errors.first.message).to include("does not exist")
    end
  end

  describe "reference checks" do
    it "flags unknown catalog refs, tools, approval lists, contracts, constraints and credentials" do
      yaml = full_yaml
      yaml["spec"]["tools"]["mcp"] = [
        { "ref" => "nope" },
        { "ref" => "forge", "allow" => %w[get_pr zap uncontracted], "require_approval" => ["merge_pr"],
          "policy_exceptions" => ["delete_branch"],
          "constraints" => { "merge_pr" => { "repo" => "x" }, "get_pr" => { "owner" => "x" } } },
        { "ref" => "loki", "credentials" => ["loki-token"] }
      ]
      yaml["spec"]["credentials"].reject! { |c| c["engine"] == "github" }
      yaml["spec"]["tools"]["scripts"].pop
      msgs = errors(yaml)
      expect(msgs).to include(
        a_string_matching(
          %r{\Aerror: #/spec/tools/mcp/0/ref: unknown catalog tool nope \(known: [a-z, ]*forge, [a-z, ]+\)\z}
        ),
        "error: #/spec/tools/mcp/1/allow: forge has no tool zap",
        "error: #/spec/tools/mcp/1: merge_pr is not an allowed tool of forge",
        "error: #/spec/tools/mcp/1: delete_branch is not an allowed tool of forge",
        "error: #/spec/tools/mcp/1/allow: forge.uncontracted has no OpenAPPA contract in the catalog",
        "error: #/spec/tools/mcp/1/constraints: forge has no tool merge_pr",
        "error: #/spec/tools/mcp/1/constraints/get_pr: forge does not allow constraining owner",
        "error: #/spec/tools/mcp/1/credentials: forge needs a github credential for GITHUB_TOKEN; " \
        "declare one under credentials and name it in this entry's credentials"
      )
      expect(msgs.grep(%r{mcp/2})).to eq([])
    end

    it "fails the example agent when notion's credential binding is missing or ambiguous" do
      yaml = YAML.safe_load_file(File.join(AgentFixture::EXAMPLE_DIR, "agent.yaml"))
      notion = yaml["spec"]["tools"]["mcp"].index { |m| m["ref"] == "notion" }
      yaml["spec"]["tools"]["mcp"][notion].delete("credentials")
      yaml["spec"]["credentials"].reject! { |c| c["name"] == "notion-token" }
      missing = "error: #/spec/tools/mcp/#{notion}/credentials: notion needs a kv credential for NOTION_TOKEN; " \
                "declare one under credentials and name it in this entry's credentials"
      expect(errors(yaml)).to include(missing) # loki-token, the only kv credential, is not a fallback
      yaml["spec"]["credentials"] << { "name" => "notion-token", "engine" => "kv", "path" => "secret/fleet/notion" }
      yaml["spec"]["tools"]["mcp"][notion]["credentials"] = %w[loki-token notion-token]
      expect(errors(yaml, name: "b")).to include(
        "error: #/spec/tools/mcp/#{notion}/credentials: notion needs one kv credential for NOTION_TOKEN " \
        "but this entry's credentials name 2: loki-token, notion-token"
      )
    end

    it "fails the example agent when the shell lists a CLI or is bound credentials (ADR-0011)" do
      yaml = YAML.safe_load_file(File.join(AgentFixture::EXAMPLE_DIR, "agent.yaml"))
      cli = yaml["spec"]["tools"]["cli"]
      cli["commands"] = %w[jq kubectl@1.31]
      text_tools = Fleet::Contracts::ShellCommands::TEXT_TOOLS.join(", ")
      expect(errors(yaml)).to include(
        "error: #/spec/tools/cli/commands/1: kubectl@1.31 is not a text tool; the shell runs only #{text_tools} " \
        "and gets no credentials. Reach services through platform tool services (tools.mcp, design §9.2)"
      )
      cli["credentials"] = { "kubectl" => { "allow" => ["k8s-payments-ro"] } }
      expect(errors(yaml, name: "b").grep(%r{tools/cli}).join).to include("credentials")
    end

    it "rejects approval-gated credentials on scripts and kv paths written as the API path" do
      yaml = full_yaml
      yaml["spec"]["tools"]["scripts"][1]["credentials"] = ["k8s-rollback"]
      yaml["spec"]["credentials"].find { |c| c["name"] == "loki-token" }["path"] = "secret/data/loki"
      expect(errors(yaml)).to include(
        "error: #/spec/tools/scripts/1/credentials: credential k8s-rollback requires approval; " \
        "a script cannot receive it",
        "error: #/spec/credentials/3/path: kv credential loki-token kv path \"secret/data/loki\" names the KV v2 " \
        "API path; write it as `vault kv get` takes it (secret/loki)"
      )
    end

    it "flags missing scripts, unknown script credentials, missing skills and duplicate skill names" do
      yaml = full_yaml
      yaml["spec"]["tools"]["scripts"] = [{ "path" => "scripts/gone.py", "credentials" => ["nope"] }]
      yaml["spec"]["skills"] = ["skills/one.md", "skills/two.md", "skills/missing.md"]
      files = { "skills/one.md" => AgentFixture::SKILL_MD, "skills/two.md" => AgentFixture::SKILL_MD }
      msgs = errors(yaml, files: files)
      expect(msgs).to include(
        "error: #/spec/tools/scripts/0/path: scripts/gone.py does not exist",
        "error: #/spec/tools/scripts/0/credentials: unknown credential nope",
        "error: #/spec/skills/1: skill name one is also used by skill 0"
      )
      expect(msgs.grep(%r{skills/missing.md does not resolve}).size).to eq(1)
    end

    it "warns about skills without descriptions and load_skill without skills" do
      yaml = full_yaml
      yaml["spec"]["skills"] = ["skills/bare.md"]
      result = validate(yaml, files: { "skills/bare.md" => "No front matter\n", "scripts/one.py" => "",
                                       "scripts/two.rb" => "" })
      expect(result.warnings.map(&:message)).to include("skill skills/bare.md has no description in its front matter")
      yaml["spec"]["skills"] = []
      result = validate(yaml, name: "b")
      expect(result.warnings.map(&:message)).to include("load_skill is listed but the agent has no skills")
    end

    it "flags duplicate credentials, kv without path, and database trigger credentials" do
      yaml = full_yaml
      yaml["spec"]["credentials"] << { "name" => "k8s-ro", "engine" => "kubernetes" }
      yaml["spec"]["credentials"] << { "name" => "secret", "engine" => "kv" }
      yaml["spec"]["triggers"][3]["credential"] = "k8s-ro"
      msgs = errors(yaml)
      expect(msgs).to include(
        "error: #/spec/credentials: credential k8s-ro is declared 2 times",
        "error: #/spec/credentials/7/path: kv credential secret needs a path",
        "error: #/spec/triggers/3/credential: credential k8s-ro is not a database credential"
      )
      yaml["spec"]["triggers"][3]["credential"] = "ghost"
      expect(errors(yaml, name: "b")).to include("error: #/spec/triggers/3/credential: unknown credential ghost")
    end

    it "flags misconfigured database, github and aws credentials at the field" do
      yaml = full_yaml
      yaml["spec"]["credentials"] << { "name" => "pg-ro", "engine" => "database", "role" => "ro" }
      yaml["spec"]["credentials"] << { "name" => "gh", "engine" => "github", "repos" => ["org/api"] }
      yaml["spec"]["credentials"] << { "name" => "aws-ro", "engine" => "aws", "role" => "ro", "ttl" => "2h" }
      yaml["spec"]["tools"]["scripts"][0]["credentials"] = ["pg-ro"]
      expect(errors(yaml)).to include(
        "error: #/spec/credentials/6/target: database credential pg-ro is bound to a server or script and needs " \
        "a target (postgres://host:port/dbname)",
        "error: #/spec/credentials/7/permissions: github credential gh needs permissions; a token with every " \
        "permission of the app is never issued",
        "error: #/spec/credentials/8/ttl: aws credential aws-ro ttl must be 15m to 1h (STS session length), not 7200s"
      )
    end

    it "flags spawn_subagent and await_subagents when subagents are disabled" do
      yaml = full_yaml
      yaml["spec"]["subagents"]["enabled"] = false
      yaml["spec"]["tools"]["builtins"] |= ["await_subagents"]
      expect(errors(yaml))
        .to include("error: #/spec/tools/builtins: spawn_subagent is listed but subagents.enabled is false",
                    "error: #/spec/tools/builtins: await_subagents is listed but subagents.enabled is false")
    end
  end

  describe "policy checks" do
    it "enforces platform budget caps and tool-capable models" do
      yaml = full_yaml
      yaml["spec"]["budget"] = { "max_usd" => 100, "max_turns" => 1000, "max_tool_calls" => 5000,
                                 "max_wallclock" => "2d" }
      yaml["spec"]["model"] = { "primary" => "gpt-5", "fallbacks" => ["openai/text-embedding-3-small"] }
      msgs = errors(yaml)
      expect(msgs).to include(
        "error: #/spec/budget/max_usd: $100.000000 exceeds the platform cap of $50.000000",
        "error: #/spec/budget/max_turns: 1000 exceeds the platform cap of 500",
        "error: #/spec/budget/max_tool_calls: 5000 exceeds the platform cap of 2000",
        "error: #/spec/budget/max_wallclock: 172800 exceeds the platform cap of 86400",
        "error: #/spec/model/primary: gpt-5 is not a tool-capable model or platform alias",
        "error: #/spec/model/fallbacks/0: openai/text-embedding-3-small does not support tools; fallbacks must"
      )
    end

    it "checks models against the platform model config and reports one that cannot load" do
      report = described_class::Report.new
      spec = Fleet::Contracts::ModelSpec.new(primary: "default-cheap", fallbacks: ["triton/llama-3-3-70b-instruct"])
      described_class::PolicyChecks.check_models(spec, report, env: {})
      expect(report.errors).to eq([])
      described_class::PolicyChecks.check_models(spec, report, env: { "FLEET_MODEL_CONFIG" => "/nonexistent.yaml" })
      expect(report.errors.map(&:to_s))
        .to eq(["error: #/spec/model: cannot load the platform model config: model config /nonexistent.yaml: " \
                "No such file or directory @ rb_sysopen - /nonexistent.yaml"])
    end

    it "requires database trigger queries to be a single read-only SELECT with a cursor" do
      yaml = full_yaml
      base = yaml["spec"]["triggers"][3]
      queries = [
        "SELECT 1; DELETE FROM x",
        "UPDATE x SET a = 1 WHERE b > :cursor",
        "WITH c AS (DELETE FROM x RETURNING id) INSERT INTO y SELECT * FROM c",
        "WITH c AS (x) y",
        "SELECT id FROM x"
      ]
      yaml["spec"]["triggers"] = queries.map { |q| Marshal.load(Marshal.dump(base)).merge("query" => q) }
      msgs = errors(yaml)
      expect(msgs).to include(
        "error: #/spec/triggers/0/query: query must contain a single statement",
        "error: #/spec/triggers/0/query: query must be read-only (found DELETE)",
        "error: #/spec/triggers/1/query: query must start with SELECT or WITH",
        "error: #/spec/triggers/1/query: query must be read-only (found UPDATE)",
        "error: #/spec/triggers/2/query: query must be read-only (found DELETE)",
        "error: #/spec/triggers/3/query: a WITH query must end in a SELECT",
        "error: #/spec/triggers/4/query: query must reference :cursor so polling can advance"
      )
      sql = "-- recent\nWITH r AS (SELECT * FROM x /* all */)\nSELECT id FROM r WHERE t > :cursor;"
      good = base.merge("query" => sql)
      yaml["spec"]["triggers"] = [good]
      expect(errors(yaml, name: "b").grep(/query/)).to eq([])
    end

    it "requires a credential-free postgres target and an interval at or above the floor" do
      yaml = full_yaml
      base = yaml["spec"]["triggers"][3]
      cases = [
        { "target" => "mysql://db/x" }, { "target" => "postgres://u:p@db/x", "interval" => "30s" },
        { "target" => "postgresql:///x" }, { "target" => "postgres://db" }, { "target" => "postgres://db x/y" },
        { "interval" => "2h" }
      ]
      yaml["spec"]["triggers"] = cases.map { |c| Marshal.load(Marshal.dump(base)).merge(c) }
      msgs = validate(yaml).errors.map(&:to_s).grep(%r{/(target|interval)})
      expect(msgs).to eq([
                           "error: #/spec/triggers/0/target: target scheme must be one of postgres, postgresql",
                           "error: #/spec/triggers/1/target: target must not carry credentials; they come from Vault",
                           "error: #/spec/triggers/1/interval: interval must be at least 60s",
                           "error: #/spec/triggers/2/target: target needs a host",
                           "error: #/spec/triggers/3/target: target needs a database name",
                           "error: #/spec/triggers/4/target: target is not a valid URL"
                         ])
    end

    it "checks queue triggers: the queue URL, batch size, visibility timeout and dedupe key" do
      yaml = full_yaml
      sqs = "https://sqs.us-east-1.amazonaws.com/123456789012/orders"
      yaml["spec"]["triggers"] = [
        { "type" => "queue", "queue" => sqs, "dedupe_key" => "{{ message.order_id }}", "batch_size" => 5,
          "visibility_timeout" => "5m" },
        { "type" => "queue", "queue" => "http://evil.example/123456789012/orders", "batch_size" => 11,
          "visibility_timeout" => "10s", "dedupe_key" => "static" },
        { "type" => "queue" }
      ]
      expect(errors(yaml).grep(%r{triggers/[12]})).to eq(["error: #/spec/triggers/2: queue trigger requires queue"])
      yaml["spec"]["triggers"].pop
      expected = [
        "1/queue: queue must be an https URL on an amazonaws.com host " \
        "(or http on a loopback address for a local SQS-compatible service)",
        "1/batch_size: batch_size must be at most 10 (an SQS receive limit)",
        "1/visibility_timeout: visibility_timeout must be between 20s and 12h",
        "1/dedupe_key: dedupe_key must reference the message, e.g. {{ message.id }} or {{ message_id }}"
      ]
      expect(errors(yaml, name: "q").grep(/triggers/)).to eq(expected.map { |e| "error: #/spec/triggers/#{e}" })
    end

    it "checks pagerduty trigger filters: known event types and urgencies, no blanks or repeats" do
      yaml = full_yaml
      yaml["spec"]["triggers"] = [
        { "type" => "pagerduty" },
        { "type" => "pagerduty", "event_types" => %w[incident.triggered incident.reopened],
          "services" => %w[PF9KMXH Checkout], "urgencies" => ["high"], "on_resolve" => "ignore" },
        { "type" => "pagerduty", "event_types" => ["incident.created"], "urgencies" => [], "services" => %w[A A] }
      ]
      known = Fleet::Schema::PagerdutyTrigger::INCIDENT_EVENT_TYPES.join(", ")
      expected = [
        "2/event_types: event_types has unknown incident.created; expected #{known}",
        "2/urgencies: urgencies must not be empty; leave it out to match every value",
        "2/services: services lists a value twice"
      ]
      expect(errors(yaml, name: "pd").grep(/triggers/)).to eq(expected.map { |e| "error: #/spec/triggers/#{e}" })
    end

    it "validates egress host:port entries" do
      yaml = full_yaml
      yaml["spec"]["sandbox"]["egress"]["allow"] = ["loki.internal", "bad_host:443", "ok.internal:99999", "a:1:2",
                                                    "api.github.com:443"]
      msgs = errors(yaml).grep(/egress/)
      expect(msgs.map { |m| m[%r{allow/(\d)}, 1] }).to eq(%w[0 1 2 3])
    end

    it "requires approval for mutating tools unless excepted and never for destructive ones" do
      yaml = full_yaml
      yaml["spec"]["tools"]["mcp"] = [
        { "ref" => "forge", "allow" => %w[merge_pr delete_branch], "policy_exceptions" => ["delete_branch"],
          "credentials" => ["github-app"] },
        { "ref" => "notion", "allow" => ["create_writeup"], "policy_exceptions" => ["create_writeup"],
          "credentials" => ["notion-token"] }
      ]
      msgs = errors(yaml)
      expect(msgs).to include(
        "error: #/spec/tools/mcp/0/policy_exceptions: delete_branch is destructive and cannot be excepted",
        "error: #/spec/tools/mcp: forge__merge_pr is a write tool and must require approval; " \
        "list it under policy_exceptions to opt out"
      )
      expect(msgs.grep(/create_writeup/)).to eq([])
    end

    it "ignores policy exceptions naming tools that are not exposed" do
      yaml = full_yaml
      yaml["spec"]["tools"]["mcp"] = [{ "ref" => "forge", "allow" => ["get_pr"], "policy_exceptions" => ["get_pr"],
                                        "credentials" => ["github-app"] }]
      expect(errors(yaml).grep(/destructive/)).to eq([])
    end

    it "treats a tool whose server has no mcp config as not excepted" do
      tool = Fleet::Contracts::ToolSchema.new(name: "x__y", description: "", input_schema: {}, server: "x",
                                              risk: "write")
      manifest = Fleet::Schema::AgentManifest.load(AgentFixture.write_agent(File.join(root, "agents", "m")),
                                                   repo_root: root)
      expect(described_class::PolicyChecks.excepted?(manifest, tool)).to be(false)
    end

    it "checks cli policy regexes and that declared commands can run something" do
      yaml = full_yaml
      yaml["spec"]["tools"]["cli"] = { "commands" => ["jq"], "policy" => { "deny" => ["(unclosed"] } }
      msgs = errors(yaml)
      expect(msgs.grep(%r{policy/deny/0: invalid regex}).size).to eq(1)
      expect(msgs).to include("error: #/spec/tools/cli/policy: cli commands are declared but the policy allows nothing")
      yaml["spec"]["tools"]["cli"] = { "commands" => [], "policy" => { "allow" => [] } }
      expect(errors(yaml, name: "b").grep(/cli/)).to eq([])
    end

    it "requires approvers when anything needs approval" do
      yaml = full_yaml
      yaml["spec"]["approvals"] = { "approvers" => [] }
      expect(errors(yaml)).to include("error: #/spec/approvals/approvers: tools or credentials require approval " \
                                      "but no approvers are listed")
      yaml = Marshal.load(Marshal.dump(AgentFixture::MINIMAL_AGENT))
      expect(errors(yaml, name: "b", instructions: "# Do\n").grep(/approvers/)).to eq([])
    end

    it "caps subagent depth and warns on observe mode" do
      yaml = full_yaml
      yaml["spec"]["subagents"]["max_depth"] = 9
      yaml["spec"]["policy"]["enforcement"] = "observe"
      result = validate(yaml)
      expect(result.errors.map(&:to_s)).to include("error: #/spec/subagents/max_depth: 9 exceeds the platform cap of 3")
      expect(result.warnings.map(&:path)).to include("#/spec/policy/enforcement")
    end

    it "accepts allowed subagents named alone or as team/name and flags anything else" do
      yaml = full_yaml
      yaml["spec"]["subagents"]["allowed"] = ["log-digger", "payments/deploy-historian", "Bad Name", "a/b/c"]
      expect(errors(yaml).grep(/subagents/)).to eq(
        ['error: #/spec/subagents/allowed/2: "Bad Name" is not an agent name or team/name',
         'error: #/spec/subagents/allowed/3: "a/b/c" is not an agent name or team/name']
      )
    end
  end

  describe "prompt checks" do
    it "reports a missing or empty instructions file" do
      expect(errors(full_yaml, instructions: nil)).to include("error: agent.md: instructions file does not exist")
      expect(errors(full_yaml, instructions: "---\nname: full\n---\n",
                               name: "b")).to include("error: agent.md: instructions are empty")
    end

    it "enforces the size limit, front matter name and heading warning" do
      huge = "---\nname: other\n---\n#{'x' * (Fleet::Controller::Config::INSTRUCTIONS_MAX_BYTES + 1)}"
      result = validate(full_yaml, instructions: huge)
      expect(result.errors.map(&:message)).to include(
        "instructions are #{Fleet::Controller::Config::INSTRUCTIONS_MAX_BYTES + 1} bytes; the limit is 65536",
        "front matter name other does not match metadata.name full"
      )
      expect(result.warnings.map(&:message))
        .to include("instructions have no section headings; add a Procedure section")
    end

    it "detects secrets in agent.md, agent.yaml and skills" do
      yaml = full_yaml
      yaml["metadata"]["description"] = "key AKIAABCDEFGHIJKLMNOP"
      files = AgentFixture.default_files(yaml)
      files["skills/one.md"] = "#{AgentFixture::SKILL_MD}\nghp_abcdefghijklmnopqrstuvwxyz0123456789\n"
      msgs = errors(yaml, instructions: "# Use sk-abcdefghijklmnopqrstuvwxyz for auth\n", files: files)
      expect(msgs).to include(
        "error: agent.md: contains what looks like a OpenAI/Anthropic style API key; move it to a credential",
        "error: agent.yaml: contains what looks like a AWS access key id; move it to a credential",
        "error: skills/one.md: contains what looks like a GitHub token; move it to a credential"
      )
    end
  end

  describe "resolution failures" do
    it "reports introspector errors and stops before policy checks" do
      failing = AgentFixture::FakeIntrospector.new(failures: { "one" => "untyped parameter" })
      result = validate(full_yaml, introspector: failing)
      script = File.join(root, "agents", "a", "scripts", "one.py")
      expect(result.errors.map(&:to_s)).to eq(["error: #/spec/tools/scripts: #{script}: untyped parameter"])
      expect(result.plan).to be_nil
    end

    it "reports resolver errors when the catalog disagrees with the manifest" do
      broken = Fleet::Controller::Catalog.new({})
      result = described_class.validate(AgentFixture.write_agent(File.join(root, "agents", "a")), broken,
                                        introspector: introspector, repo_root: root)
      expect(result.errors.map(&:to_s)).to include("error: #/spec/tools: unknown catalog tool loki")
    end

    it "flags duplicate and invalid tool names" do
      dup = AgentFixture::FakeIntrospector.new(tools_for: lambda { |_path|
        [Fleet::Controller::ScriptIntrospector::ScriptTool.new(name: "same", description: "", input_schema: {}),
         Fleet::Controller::ScriptIntrospector::ScriptTool.new(name: "Bad-Name", description: "", input_schema: {})]
      })
      msgs = errors(full_yaml, introspector: dup)
      expect(msgs).to include("error: #/spec/tools: tool name scripts__same is exposed 2 times",
                              "error: #/spec/tools: tool name scripts__Bad-Name is not a valid identifier")
    end
  end
end

RSpec.describe Fleet::Controller::Validator::Report do
  it "separates errors from warnings" do
    report = described_class.new
    report.error("a", "bad")
    report.warning("b", "meh")
    expect(report.errors.map(&:to_s)).to eq(["error: a: bad"])
    expect(report.warnings.map(&:to_s)).to eq(["warning: b: meh"])
    expect(report.issues.size).to eq(2)
  end
end
