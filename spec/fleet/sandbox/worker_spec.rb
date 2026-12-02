# typed: false
# frozen_string_literal: true

require "logger"
require "net/http"
require "stringio"
require "fleet/sandbox/worker"
require "support/sandbox_helpers"

RSpec.describe Fleet::Sandbox::Worker do
  include SandboxHelpers

  let(:log) { StringIO.new }
  let(:env) do
    ENV.to_h.slice("PATH", "GEM_HOME", "GEM_PATH").merge("LOKI_URL" => "http://loki:3100", "SECRET" => "no")
  end
  let(:config) do
    described_class::Config.new(run_id: "run_1", bundle_dir: SandboxHelpers::FIXTURES_DIR, appa_url: SandboxHelpers::APPA_URL,
                                scripts_port: 0, scratch_dir: scratch)
  end
  let(:worker) { described_class.new(config, env: env, logger: Logger.new(log)) }

  describe "Config.from_env" do
    it "reads the sandbox environment with defaults" do
      cfg = described_class::Config.from_env("FLEET_RUN_ID" => "r", "FLEET_BUNDLE_DIR" => "/b")
      expect(cfg.temporal_address).to eq("localhost:7233")
      expect(cfg.scripts_port).to eq(18_790)
      expect(cfg.enforcement).to be_nil
      full = described_class::Config.from_env("FLEET_RUN_ID" => "r", "FLEET_BUNDLE_DIR" => "/b",
                                              "FLEET_FLOW_ENFORCEMENT" => "enforce", "FLEET_SCRIPTS_PORT" => "1",
                                              "TEMPORAL_API_KEY" => "k", "FLEET_PLAN_JSON" => "{}")
      expect(full.enforcement).to eq("enforce")
      expect(full.scripts_port).to eq(1)
      expect(full.temporal_api_key).to eq("k")
      expect(full.ready_file).to be_nil
      ready = described_class::Config.from_env("FLEET_RUN_ID" => "r", "FLEET_BUNDLE_DIR" => "/b",
                                               "FLEET_READY_FILE" => "/tmp/x/ready")
      expect(ready.ready_file).to eq("/tmp/x/ready")
      expect { described_class::Config.from_env({}) }.to raise_error(described_class::Error, /FLEET_RUN_ID/)
    end
  end

  it "derives the task queue, enforcement and credentials from the plan and env" do
    expect(worker.task_queue).to eq("sandbox-run_1")
    expect(worker.enforcement).to eq("observe")
    expect(worker.credentials).to be_nil
    expect(worker.credentials).to be_nil
    expect(worker.appa.enforcement).to eq("observe")
    enforced_config = described_class::Config.new(run_id: "r", bundle_dir: SandboxHelpers::FIXTURES_DIR,
                                                  enforcement: "enforce")
    enforced = described_class.new(enforced_config, env: env.merge(SandboxHelpers::VAULT_ENV), logger: Logger.new(log))
    expect(enforced.enforcement).to eq("enforce")
    expect(enforced.credentials).to be_a(Fleet::Sandbox::Credentials)
  end

  it "starts the scripts server over HTTP and adds it to the MCP servers" do
    WebMock.allow_net_connect!
    url = worker.start_scripts_server
    expect(url).to match(%r{\Ahttp://127\.0\.0\.1:\d+/mcp\z})
    servers = worker.mcp_servers(url)
    expect(servers.map(&:name)).to eq(%w[loki scripts])
    expect(servers.last.url).to eq(url)
    expect(worker.mcp_servers(nil).map(&:name)).to eq(%w[loki])
    declared = Fleet::Contracts::McpServerSpec.new(name: "scripts", transport: "streamable", url: "http://x/mcp")
    with_declared = worker.bundle.plan.to_h.merge("mcp_servers" => [declared.to_h])
    allow(worker).to receive(:plan).and_return(Fleet::Contracts::RunPlan.from_hash(with_declared))
    expect(worker.mcp_servers(url).map(&:url)).to eq([url]) # the worker's bound URL wins
    expect(worker.mcp_servers(nil).map(&:name)).to eq([])
  ensure
    worker.shutdown
    WebMock.disable_net_connect!
  end

  it "touches the ready file when configured and does nothing otherwise" do
    expect { worker.signal_ready }.not_to raise_error
    path = File.join(scratch, "nested", "ready")
    with_ready = described_class.new(described_class::Config.new(run_id: "run_1", bundle_dir: SandboxHelpers::FIXTURES_DIR,
                                                                 scratch_dir: scratch, ready_file: path),
                                     env: env, logger: Logger.new(log))
    with_ready.signal_ready
    expect(File.read(path)).to match(/\A\d{4}-\d{2}-\d{2}T/)
  end

  it "skips the scripts server when the plan has no scripts" do
    plan = worker.bundle.plan.to_h.merge("tools" => [])
    quiet_config = described_class::Config.new(run_id: "r", bundle_dir: SandboxHelpers::FIXTURES_DIR,
                                               plan_json: plan.to_json)
    quiet = described_class.new(quiet_config, env: env, logger: Logger.new(log))
    expect(quiet.start_scripts_server).to be_nil
    quiet.shutdown
  end

  it "builds the MCP pool with passthrough env and renders credentials for servers" do
    allow(worker).to receive(:start_scripts_server).and_return("http://127.0.0.1:1/mcp")
    pool = worker.mcp
    expect(worker.mcp).to equal(pool)
    expect(pool.names).to eq(%w[loki scripts])
    base_env = pool.instance_variable_get(:@base_env)
    expect(base_env).to include("PATH")
    expect(base_env).not_to have_key("LOKI_URL")
    expect(base_env).not_to have_key("SECRET")
    expect(pool.instance_variable_get(:@credential_value)).to be_nil
    expect(pool.instance_variable_get(:@mount_token)).to be_nil

    mounted = described_class.new(config, env: env.merge("FLEET_MCP_RUN_TOKEN" => "bearer",
                                                         "FLEET_PLATFORM_MCP_URL" => "http://control/mcp"),
                                          logger: Logger.new(log))
    allow(mounted).to receive(:start_scripts_server).and_return(nil)
    expect(mounted.mcp.instance_variable_get(:@mount_token)).to eq("bearer")
    expect(mounted.mcp.instance_variable_get(:@platform_url)).to eq("http://control/mcp")

    vault = described_class.new(config, env: env.merge(SandboxHelpers::VAULT_ENV), logger: Logger.new(log))
    allow(vault).to receive(:start_scripts_server).and_return(nil)
    stub_vault_read("secret/data/loki", { data: { token: "jwt", other: "x" } })
    renderer = vault.mcp.instance_variable_get(:@credential_value)
    expect(renderer.call("loki", "LOKI_TOKEN")).to eq("jwt")
  end

  it "hands the shell the plan's policy and nothing to authenticate with" do
    shell_worker = described_class.new(config, env: env.merge(SandboxHelpers::VAULT_ENV), logger: Logger.new(log))
    allow(shell_worker).to receive(:start_scripts_server).and_return(nil)
    shell = shell_worker.invoke.instance_variable_get(:@shell)
    expect(shell.instance_variable_get(:@policy)).to eq(shell_worker.plan.cli_policy)
    expect(shell.env.keys).to eq(%w[PATH HOME TMPDIR LANG])
    expect(shell.instance_variable_get(:@network)).to eq("host")
    pod = described_class.new(config, env: env.merge("FLEET_SHELL_NETWORK" => "isolated"), logger: Logger.new(log))
    allow(pod).to receive(:start_scripts_server).and_return(nil)
    expect(pod.invoke.instance_variable_get(:@shell).instance_variable_get(:@network)).to eq("isolated")
  end

  it "builds the activities around invoke and outputs" do
    allow(worker).to receive(:start_scripts_server).and_return(nil)
    names = worker.activities.map { |a| a.class._activity_definition_details[:activity_name] }
    expect(names).to eq(%w[tool.invoke tool.read_more tool.turn_end tool.builtin_call tool.builtin_result])
    expect(worker.invoke).to be_a(Fleet::Sandbox::Invoke)
  end

  describe "#run" do
    let(:temporal) { { client: Temporalio::Client.allocate, worker: Temporalio::Worker.allocate } }

    before do
      allow(worker).to receive(:start_scripts_server).and_return(nil)
      allow(Temporalio::Client).to receive(:connect).and_return(temporal[:client])
      allow(Temporalio::Worker).to receive(:new).and_return(temporal[:worker])
      allow(temporal[:worker]).to receive(:run)
    end

    it "connects, opens the appa session, polls the run queue, and shuts down" do
      stub_appa_hook("session_start", { decision: "ack" })
      worker.run
      expect(Temporalio::Client).to have_received(:connect).with("localhost:7233", "default", interceptors: [])
      expect(Temporalio::Worker).to have_received(:new)
        .with(hash_including(client: temporal[:client], task_queue: "sandbox-run_1"))
      expect(temporal[:worker]).to have_received(:run).with(shutdown_signals: %w[INT TERM])
      expect(log.string).to include("polling sandbox-run_1")
      session = a_request(:post, "#{SandboxHelpers::APPA_URL}/hook").with do |r|
        body = JSON.parse(r.body)
        body == { "protocol" => 1, "adapter" => "kagent", "event" => "session_start", "root_id" => "run_1" }
      end
      expect(session).to have_been_made
    end

    it "passes an API key with TLS and fails fast when enforce mode cannot reach appa" do
      secure_config = described_class::Config.new(run_id: "r", bundle_dir: SandboxHelpers::FIXTURES_DIR,
                                                  temporal_api_key: "k", enforcement: "enforce",
                                                  appa_url: SandboxHelpers::APPA_URL)
      secure = described_class.new(secure_config, env: env, logger: Logger.new(log))
      allow(secure).to receive(:start_scripts_server).and_return(nil)
      stub_request(:post, "#{SandboxHelpers::APPA_URL}/hook").to_raise(Errno::ECONNREFUSED)
      expect { secure.run }.to raise_error(Fleet::Sandbox::Appa::Error)
      expect(Temporalio::Client).to have_received(:connect).with("localhost:7233", "default", interceptors: [],
                                                                                              api_key: "k", tls: true)
      expect(temporal[:worker]).not_to have_received(:run)
    end
  end

  describe "the authority relay" do
    define_method(:with_authorities) do |run_id: "run_1", **overrides|
      plan = worker.bundle.plan.to_h
      plan["flow_policy"] = plan["flow_policy"].merge("authorities" => ["fleet-approval"])
      cfg = described_class::Config.new(run_id: run_id, bundle_dir: SandboxHelpers::FIXTURES_DIR,
                                        plan_json: plan.to_json, authority_url: "http://gw.test/appa/authority",
                                        authority_token: "#{run_id}.sig", relay_port: 0, appa_url: SandboxHelpers::APPA_URL,
                                        scratch_dir: File.join(scratch, run_id), **overrides)
      built = described_class.new(cfg, env: env, logger: Logger.new(log))
      allow(built).to receive(:start_scripts_server).and_return(nil)
      built
    end

    define_method(:remedy_input) do |run_id|
      tool = Factories.tool_schema(name: "execute_remedy_plan", source: "appa", timeout_seconds: 10)
      invoke_input(run_id: run_id, tool: tool,
                   call: tool_call(name: "execute_remedy_plan", arguments: { "offer_id" => "abc" }))
    end

    # The runtime's consult, as the shared local runtime posts it to the one relay port.
    define_method(:consult) do |port|
      Net::HTTP.post(URI("http://127.0.0.1:#{port}/appa/authority"), "{}", "Content-Type" => "application/json")
    end

    it "reads where to forward, the run's token and where to listen from the environment" do
      cfg = described_class::Config.from_env("FLEET_RUN_ID" => "r", "FLEET_BUNDLE_DIR" => "/b",
                                             "FLEET_APPA_AUTHORITY_URL" => "http://gw/appa/authority",
                                             "FLEET_APPA_AUTHORITY_TOKEN" => "r.sig",
                                             "FLEET_APPA_RELAY_HOST" => "0.0.0.0", "FLEET_APPA_RELAY_PORT" => "1")
      expect([cfg.authority_url, cfg.authority_token, cfg.relay_host, cfg.relay_port])
        .to eq(["http://gw/appa/authority", "r.sig", "0.0.0.0", 1])
      defaults = described_class::Config.from_env("FLEET_RUN_ID" => "r", "FLEET_BUNDLE_DIR" => "/b")
      expect([defaults.authority_url, defaults.authority_token, defaults.relay_host, defaults.relay_port])
        .to eq([nil, nil, "127.0.0.1", 18_788])
    end

    it "builds the relay only when the plan names an authority, hands it to invoke, and does not listen yet" do
      expect(worker.relay).to be_nil
      relayed = with_authorities
      relay = relayed.relay
      expect(relay).to be_a(Fleet::Sandbox::Appa::Relay)
      expect([relay.host, relay.port]).to eq(["127.0.0.1", 0])
      expect(relayed.invoke.instance_variable_get(:@relay)).to equal(relay)
      expect(log.string).not_to include("appa authority relay listening on")
      relayed.shutdown
    end

    # A free loopback port, released for the relay to bind.
    define_method(:free_port) do
      probe = TCPServer.new("127.0.0.1", 0)
      probe.addr[1].tap { probe.close }
    end

    # The gateway answers every consult pending, naming a request in the caller's run; the
    # relay itself is reached over loopback.
    define_method(:stub_gateway_pending) do
      WebMock.disable_net_connect!(allow_localhost: true)
      stub_request(:post, "http://gw.test/appa/authority").to_return do |request|
        run = request.headers["Authorization"].delete_prefix("Bearer ").split(".").first
        { status: 409, headers: { "X-Fleet-Approval-Request" => "#{run}:appa:c" }, body: "{}" }
      end
    end

    define_method(:no_answer) { Fleet::Contracts::ToolInvokeOutput.new(status: "ok", content: "[appa] gave no answer") }

    it "lets two local sandboxes that share one relay port run remedies at once, each relaying its own run" do
      stub_gateway_pending
      port = free_port
      first, second = %w[run_1 run_2].map { |run| with_authorities(run_id: run, relay_port: port) }
      holding = Queue.new
      release = Queue.new
      allow(first.appa).to receive(:execute_remedy) do
        holding << true
        release.pop # run_1 keeps the port while run_2 starts its own remedy
        consult(port)
        no_answer
      end
      allow(second.appa).to receive(:execute_remedy) do
        consult(port)
        no_answer
      end

      one = Thread.new { first.invoke.call(remedy_input("run_1")) }
      holding.pop
      two = Thread.new { second.invoke.call(remedy_input("run_2")) }
      sleep 0.3 # run_2 is now waiting for the port
      expect(two).to be_alive
      release << true
      results = [one.value, two.value]

      expect(results.map { |r| [r.status, r.approval_id] })
        .to eq([%w[awaiting_approval run_1:appa:c], %w[awaiting_approval run_2:appa:c]])
      %w[run_1 run_2].each do |run|
        expect(a_request(:post, "http://gw.test/appa/authority")
                 .with(headers: { "Authorization" => "Bearer #{run}.sig" })).to have_been_made.once
      end
    ensure
      WebMock.disable_net_connect!
    end
  end
end
