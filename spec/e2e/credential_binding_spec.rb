# typed: false
# frozen_string_literal: true

require "fileutils"
require "securerandom"
require "vault"
require "yaml"
require_relative "support/probe_mcp_server"

# Credential binding end to end for team catalog servers (design §9.2, ADR-0010): each
# receives only the credential named for it, and kv credentials are read from the Vault path
# their `<mount>/<path>` names (§10, KV v2). Platform tool services, which lease their own
# credentials, are spec/e2e/tool_services_spec.rb; the shell receives none (ADR-0011).
#
# The agent has two kv credentials, loki-token declared first, and two team catalog servers
# that each need a kv credential: the shape where binding by engine alone handed the Notion
# server the Loki token. The catalog servers are probes in this process (an agents-repo
# `tools/` copied from spec/e2e/fixtures/credential_binding with their `url` pointed at the
# probes).
#
# The plan example reads the deployed run plan back from Postgres. The Vault examples run
# the agents: control issues the run's Vault token and the sandbox leases each credential
# from dev Vault's KV at first use. They need FLEET_E2E_VAULT=1.
RSpec.describe "Credential binding end to end", :e2e do
  let(:suffix) { SecureRandom.hex(3) }
  let(:agent_name) { "e2e-credbind-#{suffix}" }
  let(:probes) { E2E::ProbeMcpServer.new(%w[lokiprobe notionprobe]).start }

  after { probes.stop }

  describe "catalog servers" do
    let(:secrets) { { "loki" => "loki-#{SecureRandom.hex(8)}", "notion" => "notion-#{SecureRandom.hex(8)}" } }

    it "stores a run plan that gives each catalog server only the credential named for it" do
      record = deploy_agent(agent_dir("e2e-credbind", agent_name))
      plan = store.find_agent_version(record.plan.agent, bundle_hash: record.bundle_hash).plan
      servers = plan.mcp_servers.index_by(&:name)

      expect(servers.keys).to eq(%w[lokiprobe notionprobe])
      expect(servers["lokiprobe"].credentials).to eq(["loki-token"])
      expect(servers["lokiprobe"].env).to eq({ "LOKI_TOKEN" => "{{ credential.loki-token }}" })
      expect(servers["notionprobe"].credentials).to eq(["notion-token"]) # not loki-token, the first kv credential
      expect(servers["notionprobe"].env).to eq({ "NOTION_TOKEN" => "{{ credential.notion-token }}" })
      expect(servers["lokiprobe"].url).to eq(probes.url_for("lokiprobe"))
      expect(plan.credentials.map(&:path)).to eq(%W[secret/#{vault_path(agent_name, 'loki')}
                                                    secret/#{vault_path(agent_name, 'notion')}])
    end

    it "fills each server's inject with its own leased Vault value, read from the KV v2 data path" do
      skip "the sandbox leases credentials from Vault: run with FLEET_E2E_VAULT=1" unless stack.vault?

      dir = agent_dir("e2e-credbind", agent_name)
      configure_vault(agent_name, secrets.transform_values { |v| { "token" => v } })
      # A decoy where the old doubled prefix (secret/data/secret/...) would have read: the run
      # must not present it (nor could it read it).
      decoy = "decoy-#{SecureRandom.hex(8)}"
      secrets.each_key do |service|
        vault.logical.write("secret/data/secret/#{vault_path(agent_name, service)}", data: { "token" => decoy })
      end
      deploy_agent(dir)
      fake_llm.load("credential_binding")
      reply = gateway.start_run("e2e", agent_name, { "text" => "who are you" })
      expect(reply.status).to eq(202)

      outcome = wait_for_workflow(reply.body.fetch("workflow_id"))
      expect(outcome["status"]).to eq("succeeded")

      # What each server actually received, on every request its client made: the leased value
      # of the credential bound to its inject variable, never the literal placeholder.
      seen = probes.requests.group_by(&:server).transform_values { |rs| rs.map(&:authorization).uniq }
      expect(seen).to eq("lokiprobe" => ["Bearer #{secrets['loki']}"],
                         "notionprobe" => ["Bearer #{secrets['notion']}"])
      expect(seen.values.join).not_to include("{{", decoy)
      calls = probes.requests.select { |r| r.rpc_method == "tools/call" }.map(&:server)
      expect(calls).to contain_exactly("lokiprobe", "notionprobe")

      run_id = reply.body.fetch("run_id")
      results = transcript(run_id).select { |m| m.role == "tool" }.map(&:content)
      expect(results).to include(a_string_including("server=lokiprobe"), a_string_including("server=notionprobe"))
      expect(results.join).not_to include(secrets["loki"], secrets["notion"])
    end
  end

  # ---- helpers

  define_method(:vault) { Vault::Client.new(address: stack.vault_url, token: "root") }

  # The fixture agents repo, copied under the stack's work dir with `fixture` renamed to
  # `name`, its kv paths under that name, and the catalog entries pointed at the probes.
  define_method(:agent_dir) do |fixture, name|
    root = File.join(stack.work_dir, "credbind", name)
    FileUtils.rm_rf(root)
    FileUtils.mkdir_p(File.dirname(root))
    FileUtils.cp_r(File.expand_path("fixtures/credential_binding", __dir__), root)
    point_tools_at_probes(root)
    dir = File.join(root, "agents", name)
    FileUtils.mv(File.join(root, "agents", fixture), dir)
    rewrite(File.join(dir, "agent.yaml")) do |agent|
      agent["metadata"]["name"] = name
      agent["spec"]["credentials"].each do |c|
        c["path"] = "secret/#{vault_path(name, c['name'].delete_suffix('-token'))}"
      end
    end
    dir
  end

  define_method(:point_tools_at_probes) do |root|
    %w[lokiprobe notionprobe].each do |name|
      rewrite(File.join(root, "tools", name, "tool.yaml")) { |tool| tool["spec"]["url"] = probes.url_for(name) }
    end
  end

  define_method(:rewrite) do |path, &block|
    doc = YAML.safe_load_file(path)
    block.call(doc)
    File.write(path, YAML.dump(doc))
  end

  # The secret's path on the `secret` mount; the credential path is `secret/` + this.
  define_method(:vault_path) { |name, service| "fleet/e2e/#{name}/#{service}" }

  # Writes the agent's KV secrets; `data` maps each service to its secret's key/value pairs.
  # Control generates the run's Vault policy from the plan (Fleet::VaultPolicy), so the run
  # token can read exactly these paths.
  define_method(:configure_vault) do |name, data|
    data.each { |service, values| vault.logical.write("secret/data/#{vault_path(name, service)}", data: values) }
  end
end
