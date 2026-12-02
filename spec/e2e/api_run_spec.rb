# typed: false
# frozen_string_literal: true

# POST /api/runs through the real gateway; the shape of the template in docs/e2e.md.
RSpec.describe "API-triggered run end to end", :e2e do
  before { deploy_agent("e2e-echo") }

  it "starts a run from the API and serves it back from GET /runs/:id" do
    fake_llm.load("echo_then_answer")
    reply = gateway.start_run("e2e", "e2e-echo", { "text" => "hello" }, caller: { "type" => "user", "id" => "e2e" })
    expect(reply.status).to eq(202)

    outcome = wait_for_workflow(reply.body.fetch("workflow_id"))
    expect(outcome["status"]).to eq("succeeded")

    run_id = reply.body.fetch("run_id")
    expect(transcript(run_id).map(&:role)).to include("tool")
    expect(transcript(run_id)[1].content).to include("Trigger source: api", "caller user:e2e", '"text": "hello"')
    expect(costs(run_id).size).to eq(2)
    expect(fake_llm.requests.first.dig("body", "tools").pluck("name")).to include("scripts__echo")

    shown = gateway.run(run_id)
    expect(shown.status).to eq(200)
    expect(shown.body).to include("run_id" => run_id, "status" => "succeeded", "turns" => 2, "tool_calls" => 1)
  end

  # The gateway admits the run as pending; the workflow marks it running once the sandbox
  # is up (the model call is held, so the run is observably mid-flight), and the finish
  # records the terminal status.
  it "moves the run row from pending to running to succeeded" do
    fake_llm.load("name" => "held-answer",
                  "responses" => [{ "match" => { "contains" => "Trigger source" }, "hold" => "status-turn",
                                    "text" => "Nothing to do." }])
    reply = gateway.start_run("e2e", "e2e-echo", { "text" => "status" })
    expect(reply.status).to eq(202)
    run_id = reply.body.fetch("run_id")
    seen = [run_row(run_id).status]

    fake_llm.wait_for_requests(1) # the first model call is in flight, held at the gate
    seen << run_row(run_id).status
    fake_llm.open_gate("status-turn")
    expect(wait_for_workflow(reply.body.fetch("workflow_id"))["status"]).to eq("succeeded")
    seen << wait_for_run(run_id).status
    expect(seen).to eq(%w[pending running succeeded])
  end

  it "fails the run fast, with the reason, when the script has no matching response" do
    fake_llm.load("name" => "empty", "responses" => [])
    reply = gateway.start_run("e2e", "e2e-echo", { "text" => "nobody scripted this" })

    outcome = wait_for_workflow(reply.body.fetch("workflow_id"))
    expect(outcome["status"]).to eq("failed")
    # #1 is the streamed request; the brain asks once more unstreamed for the exact rejection.
    expect(outcome["summary"]).to include("no scripted response matches request #2")
    expect(fake_llm.requests.pluck("status")).to eq([400, 400])
    expect(fake_llm.requests.map { |r| r["body"]["stream"] }).to eq([true, false])
  end
end
