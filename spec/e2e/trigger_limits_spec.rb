# typed: false
# frozen_string_literal: true

require "fileutils"
require "securerandom"
require "yaml"

# Per-trigger `concurrency.max_parallel` (design §7.3 step 4) for sources other than
# database triggers: the gateway reads the limit from the active version's alertmanager and
# api triggers (1 each), below the gateway-wide FLEET_MAX_PARALLEL (10), and refuses a
# second concurrent event with 503 while the first run is held at the fake LLM's gate.
RSpec.describe "Per-trigger max_parallel end to end", :e2e do
  let(:agent_name) { "e2e-limit-#{SecureRandom.hex(3)}" }

  before do
    deploy_agent(agent_dir)
    fake_llm.load("trigger_limits")
  end

  it "admits one run at a time for alertmanager and api triggers with max_parallel 1" do
    first = gateway.alertmanager("e2e", agent_name, alertmanager_payload(fingerprint: "lim-#{SecureRandom.hex(4)}"))
    expect(first.status).to eq(202)
    run_id = first.body.fetch("results").first.fetch("run_id")
    fake_llm.wait_for_requests(1) # the first run is mid-turn, held at the gate

    refused_key = "lim-#{SecureRandom.hex(4)}"
    second = gateway.alertmanager("e2e", agent_name, alertmanager_payload(fingerprint: refused_key))
    expect(second.status).to eq(503)
    expect(second.body.fetch("results").first.fetch("error")).to eq("max_parallel (1) reached for e2e/#{agent_name}")

    api = gateway.start_run("e2e", agent_name, { "text" => "while busy" }, max_parallel: 5)
    expect(api.status).to eq(503)
    expect(api.body.fetch("error")).to eq("max_parallel (1) reached for e2e/#{agent_name}")

    # Postgres: one run, and both refusals recorded with the trigger's limit.
    expect(runs.pluck("run_id")).to eq([run_id])
    refused = events.reject(&:accepted)
    expect(refused.map { |e| [e.event.source, e.reason] }).to contain_exactly(
      ["alertmanager", "max_parallel (1) reached for e2e/#{agent_name}"],
      ["api", "max_parallel (1) reached for e2e/#{agent_name}"]
    )
    expect(refused.find { |e| e.event.source == "alertmanager" }.event.dedupe_key).to eq("alert:#{refused_key}")

    fake_llm.open_gate("limit")
    expect(wait_for_run(run_id).status).to eq("succeeded")

    # The slot is free again.
    again = gateway.start_run("e2e", agent_name, { "text" => "after" })
    expect(again.status).to eq(202)
    expect(wait_for_run(again.body.fetch("run_id")).status).to eq("succeeded")
    expect(runs.size).to eq(2)
  end

  # ---- helpers

  # The checked-in agent, copied under a fresh name.
  define_method(:agent_dir) do
    dir = File.join(stack.work_dir, "agents", agent_name)
    FileUtils.rm_rf(dir)
    FileUtils.mkdir_p(File.dirname(dir))
    FileUtils.cp_r(File.join(E2E::Helpers::AGENTS, "e2e-limit"), dir)
    path = File.join(dir, "agent.yaml")
    yaml = YAML.safe_load_file(path)
    yaml["metadata"]["name"] = agent_name
    File.write(path, YAML.dump(yaml))
    dir
  end

  define_method(:runs) do
    Registry::Run.where(team: "e2e", name: agent_name).order(:started_at, :run_id).map(&:attributes)
  end

  define_method(:events) do
    trigger_events.select { |e| e.event.agent.name == agent_name }
  end
end
