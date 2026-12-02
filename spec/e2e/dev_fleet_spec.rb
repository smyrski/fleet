# typed: false
# frozen_string_literal: true

# `bin/dev` (README "Run fleet locally") end to end: the real entrypoint brings up its own
# compose project (compose.dev.yaml, isolated name and free ports) with the fake LLM,
# migrates Postgres, deploys the examples and supervises Rails and the workers
# (E2E::DevFleet). The examples trigger both example agents through the gateway (the API,
# and `bin/dev trigger alert`) and the queue (`bin/dev trigger sqs`), check the runs
# succeeded in Postgres, and that the UI pages and the Temporal UI answer. After the suite
# the fleet is stopped as Ctrl-C would and removed with `bin/dev reset`. It does not use the
# shared e2e stack (`stack: false`), so running this file alone boots only the dev fleet.
RSpec.describe "Local dev fleet (bin/dev)", :e2e, stack: false do
  let(:fleet) { E2E::DevFleet.instance.start! }

  after { |example| warn("\n#{fleet.log_tail}") if example.exception }

  it "runs the hello agent from the API to success, recorded in Postgres and shown in the UI" do
    body = { "team" => "demo", "agent" => "hello", "input" => { "name" => "e2e" } }
    reply = fleet.request(:post, "/api/runs", headers: fleet.bearer("api"), body: body)
    expect(reply.code).to eq("202")
    run = fleet.wait_for_run(JSON.parse(reply.body).fetch("run_id"))
    expect(run).to include("team" => "demo", "name" => "hello", "status" => "succeeded", "turns" => "2",
                           "tool_calls" => "2")
    page = fleet.request(:get, "/ui/runs/#{run.fetch('run_id')}", headers: fleet.basic)
    expect(page.code).to eq("200")
    expect(page.body).to include("Hello, world!")
  end

  it "runs the triage example from an Alertmanager webhook sent by bin/dev trigger alert" do
    out, status = fleet.bin_dev("trigger", "alert")
    expect(status).to be_success, out
    run = fleet.wait_for_run(out[/run (run_\w+):/, 1])
    expect(run).to include("team" => "payments", "name" => "k8s-alert-triage", "status" => "succeeded")
  end

  it "runs the hello agent from an SQS message the control worker consumes" do
    id = "e2e-#{SecureRandom.hex(4)}"
    out, status = fleet.bin_dev("trigger", "sqs", JSON.generate("id" => id, "name" => "queue"))
    expect(status).to be_success, out
    run_id = E2E.wait_until(timeout_ms: 120_000, message: "a run for queue message #{id}") do
      fleet.query("SELECT run_id FROM trigger_events WHERE source = 'queue' AND run_id IS NOT NULL " \
                  "AND dedupe_key LIKE $1", ["%#{id}%"]).first&.fetch("run_id")
    end
    expect(fleet.wait_for_run(run_id)).to include("name" => "hello", "status" => "succeeded")
  end

  it "serves the web UI behind the generated password, and the Temporal UI" do
    %w[/ui /ui/runs /ui/agents /ui/agents/demo/hello /ui/agents/payments/k8s-alert-triage /ui/chargeback /ui/spend
       /ui/approvals].each do |path|
      expect([path, fleet.request(:get, path, headers: fleet.basic).code]).to eq([path, "200"])
    end
    expect(fleet.request(:get, "/ui").code).to eq("401")
    expect(fleet.request(:get, "/ui", headers: fleet.basic("wrong")).code).to eq("401")
    expect(fleet.request(:get, "/healthz").code).to eq("200")
    expect(fleet.request(:get, "/", base: fleet.temporal_ui_url).code).to eq("200")
  end
end
