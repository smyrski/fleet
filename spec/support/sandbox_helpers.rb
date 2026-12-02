# typed: false
# frozen_string_literal: true

require "fileutils"
require "json"
require "tmpdir"
require "fleet"
require "support/factories"

# Helpers shared by the sandbox specs: a per-example scratch directory and builders for
# the contracts the sandbox consumes.
module SandboxHelpers
  APPA_URL = "http://127.0.0.1:9797"
  FIXTURES_DIR = File.expand_path("../fleet/sandbox/fixtures", __dir__)
  VAULT_ENV = { "VAULT_ADDR" => "http://vault.test:8200", "VAULT_TOKEN" => "hvs.run" }.freeze

  def self.included(base)
    base.let(:scratch) { Dir.mktmpdir("fleet-spec") }
    base.after { FileUtils.rm_rf(scratch) }
  end

  def credential_spec(**overrides)
    Fleet::Contracts::CredentialSpec.new(name: "k8s", engine: "kubernetes", role: "triage", namespace: "payments",
                                         **overrides)
  end

  def tool_call(id: "call_1", name: "shell", arguments: {})
    Fleet::Contracts::ToolCall.new(id: id, name: name, arguments: arguments)
  end

  def slack_tool
    Factories.tool_schema(name: "slack__post", server: "slack", risk: "write")
  end

  def shell_tool(**overrides)
    Factories.tool_schema(name: "shell", source: "shell", idempotent: false, max_output_bytes: 40, **overrides)
  end

  def loki_tool
    Factories.tool_schema(name: "loki__query", source: "mcp", server: "loki", pinned_arguments: { "tenant" => "pay" },
                          timeout_seconds: 1)
  end

  def ok_output(content = "posted")
    Fleet::Contracts::ToolInvokeOutput.new(status: "ok", content: content, total_bytes: content.bytesize, exit_code: 0)
  end

  def invoke_input(call:, tool:, run_id: "run_1", turn: 1, approved: false)
    Fleet::Contracts::ToolInvokeInput.new(run_id: run_id, turn: turn, call: call, tool: tool,
                                          idempotency_key: "#{run_id}:#{turn}:#{call.id}", approved: approved)
  end

  def stub_vault_read(path, data, lease_id: "lease/1", status: 200)
    stub_request(:get, "http://vault.test:8200/v1/#{path}")
      .with(headers: { "X-Vault-Token" => "hvs.run" })
      .to_return(status: status, body: { lease_id: lease_id, data: data }.to_json,
                 headers: { "Content-Type" => "application/json" })
  end

  # A lease Vault issues on a write (kubernetes, aws), answered with `lease_duration`.
  def stub_vault_write(path, data, lease_id: "lease/1", lease_duration: 0, status: 200)
    stub_request(:put, "http://vault.test:8200/v1/#{path}")
      .with(headers: { "X-Vault-Token" => "hvs.run" })
      .to_return(status: status, body: { lease_id: lease_id, lease_duration: lease_duration, data: data }.to_json,
                 headers: { "Content-Type" => "application/json" })
  end

  def stub_appa_hook(event, response, status: 200)
    stub_request(:post, "#{APPA_URL}/hook")
      .with { |req| JSON.parse(req.body)["event"] == event }
      .to_return(status: status, body: response.is_a?(String) ? response : response.to_json)
  end
end
