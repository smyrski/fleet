# typed: false
# frozen_string_literal: true

require "logger"
require "stringio"
require "ruby_llm/mcp"
require "fleet/sandbox/scripts_server"
require "support/sandbox_helpers"

RSpec.describe Fleet::Sandbox::ScriptsServer do
  include SandboxHelpers

  let(:fixtures) { File.expand_path("fixtures", __dir__) }
  let(:log) { StringIO.new }
  let(:env) { ENV.to_h.slice("PATH", "GEM_HOME", "GEM_PATH") }
  let(:scripts) do
    described_class.new(bundle: Fleet::Sandbox::Bundle.load(fixtures), logger: Logger.new(log), env: env,
                        scratch_dir: File.join(scratch, "scripts"))
  end
  let(:call_tool) do
    lambda do |server, name, arguments|
      request = { jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: name, arguments: arguments } }
      JSON.parse(server.handle_json(request.to_json))["result"]
    end
  end

  let(:write_manifest) do
    ->(dir, plan, list) { File.write(File.join(dir, "manifest.json"), { "plan" => plan, "scripts" => list }.to_json) }
  end

  it "introspects every script through its SDK with schema, timeout and credentials" do
    by_name = scripts.entries.to_h { |e| [e.script.name, e] }
    expect(by_name.keys).to eq(%w[crash_signature slow big boom deploy_window])
    expect(by_name["crash_signature"].description).to eq("Classify a container crash from its last log lines.")
    expect(by_name["crash_signature"].input_schema["required"]).to eq(["logs"])
    expect(by_name["crash_signature"].timeout).to eq(5.0)
    expect(by_name["slow"].timeout).to eq(1.0)
    expect(by_name["big"].timeout).to eq(60.0)
    expect(by_name["deploy_window"].timeout).to eq(10.0)
    expect(by_name["deploy_window"].credentials).to eq(["kubernetes"])
    expect(by_name["deploy_window"].input_schema["properties"]["strict"]).to eq("type" => "boolean")
  end

  it "exposes the scripts as MCP tools named without the scripts__ prefix" do
    server = scripts.server
    listed = JSON.parse(server.handle_json({ jsonrpc: "2.0", id: 1, method: "tools/list" }.to_json))
    tools = listed["result"]["tools"].to_h { |t| [t["name"], t["inputSchema"]] }
    expect(tools.keys).to eq(%w[crash_signature slow big boom deploy_window])
    expect(tools["crash_signature"]["required"]).to eq(["logs"])
  end

  it "runs python scripts with JSON in and out" do
    server = scripts.server
    result = call_tool.call(server, "crash_signature", { logs: "OOMKilled\nexit 137", max_frames: 3 })
    expect(result["isError"]).to be_nil.or be(false)
    expect(JSON.parse(result["content"].first["text"])).to eq("kind" => "oom", "frames" => 2)
    missing = call_tool.call(server, "crash_signature", {})
    expect(missing["isError"]).to be(true)
    expect(missing["content"].first["text"]).to include("Missing required arguments")
  end

  it "times out slow scripts and reports script exceptions as tool errors" do
    server = scripts.server
    slow = call_tool.call(server, "slow", { seconds: 5 })
    expect(slow["isError"]).to be(true)
    expect(slow["content"].first["text"]).to include("timed out after 1.0s")
    failed = call_tool.call(server, "boom", { message: "bang" })
    expect(failed["isError"]).to be(true)
    expect(failed["content"].first["text"]).to eq("boom: RuntimeError: bang")
  end

  it "refuses credentialed scripts without Vault and renders them with Vault" do
    entry = scripts.entries.find { |e| e.script.name == "deploy_window" }
    response = scripts.call(entry, { "service" => "payments" })
    expect(response.error?).to be(true)
    expect(response.content.first[:text]).to include("Vault is not configured")

    credentials = Fleet::Sandbox::Credentials.allocate
    allow(credentials).to receive(:env_for) { |specs| { "KUBECONFIG" => "/tmp/#{specs.first.name}" } }
    with_vault = described_class.new(bundle: Fleet::Sandbox::Bundle.load(fixtures), credentials: credentials,
                                     logger: Logger.new(log), env: env, scratch_dir: File.join(scratch, "scripts"))
    response = with_vault.call(entry, { "service" => "payments", "strict" => true })
    expect(response.error?).to be(false)
    expect(JSON.parse(response.content.first[:text])).to include("frozen" => true)
    expect(credentials).to have_received(:env_for).with([have_attributes(name: "kubernetes")])
    failed = with_vault.call(entry, { "service" => "" })
    expect(failed.content.first[:text]).to eq("deploy_window: ArgumentError: service required")
  end

  it "reports introspection failures and scripts that do not define the named tool" do
    plan = Fleet::Sandbox::Bundle.load(fixtures).plan.to_h
    plan["tools"] = [{ "name" => "scripts__crash", "description" => "d", "input_schema" => {}, "source" => "scripts" }]
    real = File.join(fixtures, "scripts", "crash_signature.py")
    write_manifest.call(scratch, plan, [{ "name" => "crash", "path" => real }])
    expect { described_class.new(bundle: Fleet::Sandbox::Bundle.load(scratch), env: env, scratch_dir: scratch) }
      .to raise_error(described_class::Error, /defines no tool named crash/)
    File.write(File.join(scratch, "broken.py"), "raise RuntimeError('boom')\n")
    write_manifest.call(scratch, plan, [{ "name" => "crash", "path" => "broken.py" }])
    expect { described_class.new(bundle: Fleet::Sandbox::Bundle.load(scratch), env: env, scratch_dir: scratch) }
      .to raise_error(described_class::Error, /introspection of .*broken.py failed: RuntimeError: boom/)
    write_manifest.call(scratch, plan, [{ "name" => "crash", "path" => "missing.rb" }])
    expect { described_class.new(bundle: Fleet::Sandbox::Bundle.load(scratch), env: env, scratch_dir: scratch) }
      .to raise_error(described_class::Error, /introspection of .*missing.rb failed/)
  end

  it "falls back to the default timeout when neither the script nor the plan declares one" do
    expect(scripts.send(:timeout_for, nil, nil)).to eq(60.0)
  end

  it "treats a non-JSON exit as a tool error" do
    entry = scripts.entries.find { |e| e.script.name == "big" }
    broken = Fleet::Sandbox::Subprocess::Result.new(stdout: "garbage", stderr: "trace\nboom\n", exit_code: 2)
    allow(Fleet::Sandbox::Subprocess).to receive(:run).and_return(broken)
    response = scripts.call(entry, { "size" => 1 })
    expect(response.error?).to be(true)
    expect(response.content.first[:text]).to include("exited 2 without a JSON result")
    expect(log.string).to include("stderr=boom")
  end

  it "serves the real server over streamable HTTP to a ruby_llm-mcp client" do
    WebMock.allow_net_connect!
    host = scripts.http_host(port: 0).start
    client = RubyLLM::MCP.client(name: "scripts", transport_type: :streamable, config: { url: host.url })
    expect(client.tools.map(&:name)).to eq(%w[crash_signature slow big boom deploy_window])
    expect(client.tool("big").execute(size: 10).text).to eq("x" * 10)
    client.stop
  ensure
    host&.stop
    WebMock.disable_net_connect!
  end

  it "builds from a bundle directory with env-driven Vault configuration" do
    plain = described_class.from_bundle(fixtures, env: env, logger: Logger.new(log))
    expect(plain.entries.size).to eq(5)
    vault_env = env.merge("VAULT_ADDR" => "http://vault.test:8200", "VAULT_TOKEN" => "hvs.run",
                          "FLEET_PYTHON_SDK" => File.expand_path("../../../sdk/python", __dir__),
                          "PYTHONPATH" => "/extra")
    with_vault = described_class.from_bundle(fixtures, env: vault_env, logger: Logger.new(log))
    expect(with_vault.entries.size).to eq(5)
    expect(with_vault.instance_variable_get(:@credentials)).to be_a(Fleet::Sandbox::Credentials)
  end
end
