# typed: false
# frozen_string_literal: true

require "logger"
require "stringio"
require "fleet/sandbox/mcp_clients"
require "support/sandbox_helpers"

RSpec.describe Fleet::Sandbox::McpClients do
  include SandboxHelpers

  let(:log) { StringIO.new }
  let(:servers) do
    [Fleet::Contracts::McpServerSpec.new(name: "loki", transport: "streamable", url: "http://loki.test/mcp",
                                         env: { "LOKI_TOKEN" => "{{ credential.loki-token }}" },
                                         credentials: ["loki-token"]),
     Fleet::Contracts::McpServerSpec.new(name: "scripts", transport: "stdio", command: %w[fleet-scripts-server /b],
                                         env: { "A" => "1" }),
     Fleet::Contracts::McpServerSpec.new(name: "notion", transport: "stdio", command: ["fleet-mcp-notion"],
                                         env: { "NOTION_TOKEN" => "{{credential.notion-token}}", "B" => "2" },
                                         credentials: ["notion-token"]),
     Fleet::Contracts::McpServerSpec.new(name: "broken", transport: "stdio")]
  end
  let(:client) { RubyLLM::MCP::Client.allocate }
  let(:leased) { [] }
  let(:pool) do
    described_class.new(servers: servers, base_env: { "PATH" => "/bin" }, logger: Logger.new(log),
                        credential_value: lambda { |name, var|
                          leased << [name, var]
                          "leased-#{name}"
                        })
  end

  it "opens streamable clients with the bound credential's leased value as the bearer, once" do
    allow(RubyLLM::MCP).to receive(:client).and_return(client)
    expect(pool.client_for("loki")).to equal(client)
    expect(pool.client_for("loki")).to equal(client)
    expect(RubyLLM::MCP).to have_received(:client).once.with(
      name: "loki", transport_type: :streamable, request_timeout: 60_000,
      config: { url: "http://loki.test/mcp", headers: { "Authorization" => "Bearer leased-loki-token" } }
    )
    expect(leased).to eq([%w[loki-token LOKI_TOKEN]])
    expect(pool.names).to eq(%w[loki scripts notion broken])
  end

  it "renders a stdio server's inject variable to the leased value" do
    allow(RubyLLM::MCP).to receive(:client).and_return(client)
    pool.client_for("notion")
    expect(RubyLLM::MCP).to have_received(:client).with(
      name: "notion", transport_type: :stdio, request_timeout: 60_000,
      config: { command: "fleet-mcp-notion", args: [],
                env: { "PATH" => "/bin", "NOTION_TOKEN" => "leased-notion-token", "B" => "2" } }
    )
  end

  it "never sends a placeholder: unbound, unrenderable or leftover templates refuse to connect" do
    allow(RubyLLM::MCP).to receive(:client).and_return(client)
    specs = [
      Fleet::Contracts::McpServerSpec.new(name: "stray", transport: "stdio", command: ["x"],
                                          env: { "T" => "{{ credential.other }}" }, credentials: ["mine"]),
      Fleet::Contracts::McpServerSpec.new(name: "odd", transport: "stdio", command: ["x"],
                                          env: { "T" => "Bearer {{ credential.mine }}" }, credentials: ["mine"]),
      Fleet::Contracts::McpServerSpec.new(name: "two", transport: "streamable", url: "http://two.test",
                                          env: { "A" => "{{ credential.a }}", "B" => "{{ credential.b }}" },
                                          credentials: %w[a b])
    ]
    strict = described_class.new(servers: specs, credential_value: ->(name, _var) { "v-#{name}" })
    expect { strict.client_for("stray") }
      .to raise_error(described_class::Error, /T refers to credential other, which it is not bound/)
    expect { strict.client_for("odd") }.to raise_error(described_class::Error, /unrendered template in T/)
    expect { strict.client_for("two") }.to raise_error(described_class::Error, /injects 2 credentials/)
    vaultless = described_class.new(servers: servers)
    expect { vaultless.client_for("loki") }
      .to raise_error(described_class::Error, /needs credential loki-token but no Vault is configured/)
    expect(RubyLLM::MCP).not_to have_received(:client)
  end

  it "falls back to stdio with the merged env when only a command is set" do
    allow(RubyLLM::MCP).to receive(:client).and_return(client)
    pool.client_for("scripts")
    expect(RubyLLM::MCP).to have_received(:client).with(
      name: "scripts", transport_type: :stdio, request_timeout: 60_000,
      config: { command: "fleet-scripts-server", args: ["/b"], env: { "PATH" => "/bin", "A" => "1" } }
    )
    expect(log.string).to include("stdio fleet-scripts-server")
  end

  it "rejects unknown servers and specs without a transport target" do
    expect { pool.client_for("nope") }.to raise_error(described_class::Error, /unknown MCP server/)
    expect { pool.client_for("broken") }.to raise_error(described_class::Error, /neither url nor command/)
  end

  describe "#call" do
    let(:tool) { RubyLLM::MCP::Tool.allocate }

    before do
      allow(RubyLLM::MCP).to receive(:client).and_return(client)
      allow(client).to receive(:tool).with("query").and_return(tool)
      allow(client).to receive(:tool).with("missing").and_return(nil)
    end

    it "returns text content, serialises hashes, and surfaces tool errors" do
      allow(tool).to receive(:execute).with(q: "x").and_return(RubyLLM::MCP::Content.new(text: "lines"))
      expect(pool.call("loki", "query", { "q" => "x" })).to eq("lines")
      allow(tool).to receive(:execute).and_return({ ok: 1 }, nil, 42, { error: "bad input" })
      expect(pool.call("loki", "query", {})).to eq('{"ok":1}')
      expect(pool.call("loki", "query", {})).to eq("")
      expect(pool.call("loki", "query", {})).to eq("42")
      expect { pool.call("loki", "query", {}) }.to raise_error(described_class::Error, "bad input")
      expect { pool.call("loki", "missing", {}) }.to raise_error(described_class::Error, /no tool missing/)
    end

    it "calls a stdio server with no headers to carry" do
      allow(tool).to receive(:execute).and_return(RubyLLM::MCP::Content.new(text: "local"))
      expect(pool.call("scripts", "query", {}, call_id: "toolu_1")).to eq("local")
    end
  end

  it "stops every client on close and tolerates failures" do
    allow(RubyLLM::MCP).to receive(:client).and_return(client)
    pool.client_for("loki")
    allow(client).to receive(:stop).and_raise(IOError, "gone")
    pool.close
    expect(log.string).to include("mcp client stop: IOError: gone")
    expect(client).to have_received(:stop).once
    pool.close
  end

  describe "a platform tool service (ADR-0011)" do
    let(:service) do
      Fleet::Contracts::McpServerSpec.new(name: "k8s", transport: "streamable", url: "http://fleet-platform/mcp/k8s",
                                          credentials: ["k8s-ro"], service: true)
    end
    let(:tool) { RubyLLM::MCP::Tool.allocate }
    let(:seen) { [] }

    define_method(:service_pool) do |mount_token: "run-bearer", platform_url: nil|
      described_class.new(servers: [service], mount_token: mount_token, platform_url: platform_url,
                          logger: Logger.new(log), credential_value: ->(*_args) { raise "never leased in the sandbox" })
    end

    before do
      allow(RubyLLM::MCP).to receive(:client) do |config:, **|
        headers = config[:headers]
        allow(tool).to receive(:execute) do |**|
          seen << headers.slice("Authorization", "X-Fleet-Tool-Call")
          RubyLLM::MCP::Content.new(text: "ok")
        end
        client
      end
      allow(client).to receive(:tool).with("get").and_return(tool)
    end

    it "presents the run's mount bearer and each call's id, and leases nothing" do
      pool = service_pool
      pool.call("k8s", "get", {}, call_id: "toolu_1")
      pool.call("k8s", "get", {}, call_id: "toolu_2")
      pool.call("k8s", "get", {})
      expect(seen).to eq([{ "Authorization" => "Bearer run-bearer", "X-Fleet-Tool-Call" => "toolu_1" },
                          { "Authorization" => "Bearer run-bearer", "X-Fleet-Tool-Call" => "toolu_2" },
                          { "Authorization" => "Bearer run-bearer" }])
      expect(RubyLLM::MCP).to have_received(:client)
        .with(hash_including(config: hash_including(url: "http://fleet-platform/mcp/k8s")))
    end

    it "reaches the platform's mounts where FLEET_PLATFORM_MCP_URL says" do
      service_pool(platform_url: "http://127.0.0.1:3000/mcp/").client_for("k8s")
      expect(RubyLLM::MCP).to have_received(:client)
        .with(hash_including(config: hash_including(url: "http://127.0.0.1:3000/mcp/k8s")))
      service_pool(platform_url: "").client_for("k8s")
      expect(RubyLLM::MCP).to have_received(:client)
        .with(hash_including(config: hash_including(url: "http://fleet-platform/mcp/k8s")))
    end

    it "refuses to open a tool service without the run's mount bearer" do
      expect { service_pool(mount_token: nil).client_for("k8s") }
        .to raise_error(described_class::Error, /k8s needs the run's mount token/)
      expect { service_pool(mount_token: "").client_for("k8s") }.to raise_error(described_class::Error)
    end

    it "sends a team server no call id" do
      allow(client).to receive(:tool).with("query").and_return(tool)
      pool.call("loki", "query", {}, call_id: "toolu_1")
      expect(seen).to eq([{ "Authorization" => "Bearer leased-loki-token" }])
    end
  end

  it "sends no header to a streamable server without credentials, even without a renderer" do
    plain = described_class.new(servers: [Fleet::Contracts::McpServerSpec.new(name: "open", transport: "streamable",
                                                                              url: "http://open.test/mcp")])
    allow(RubyLLM::MCP).to receive(:client).and_return(client)
    plain.client_for("open")
    expect(RubyLLM::MCP).to have_received(:client)
      .with(hash_including(config: { url: "http://open.test/mcp", headers: {} }))
  end
end
