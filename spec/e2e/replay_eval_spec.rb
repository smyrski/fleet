# typed: false
# frozen_string_literal: true

require "fileutils"
require "open3"
require "rbconfig"
require "yaml"

# Replay evals end to end (design §15): a real run through the gateway is recorded from
# Postgres with `fleet record`, then replayed against a candidate copy of the agent with
# `fleet eval` as real CLI processes on the e2e Temporal (in a namespace of their own) and
# the e2e fake LLM, and the scored results land in the registry's eval_results.
RSpec.describe "Replay evals end to end", :e2e do
  let(:agent) { Fleet::Contracts::AgentRef.new(team: "e2e", name: "e2e-echo") }
  let(:work) { File.join(E2E::ROOT, "tmp", "e2e", "replay-#{SecureRandom.hex(4)}") }
  let(:candidate) { File.join(work, "agents", "e2e-echo") }
  let(:namespace) { "fleet-eval-#{SecureRandom.hex(4)}" }
  let(:judge_reply) do
    { "match" => { "contains" => "fleet-judge" },
      "text" => '{"verdicts":[{"criterion":1,"pass":true,"reason":"it echoed"}]}' }
  end

  before do
    deploy_agent("e2e-echo")
    FileUtils.mkdir_p(File.dirname(candidate))
    FileUtils.cp_r(File.join(E2E::Helpers::AGENTS, "e2e-echo"), candidate)
  end

  after { FileUtils.rm_rf(work) }

  # The CLI reads the stack's environment like the workers do (boot file, database, the
  # generated model config whose aliases the offline registry knows).
  define_method(:fleet) do |*args|
    env = stack.process_env.except("RUBYOPT")
    out, err, status = Open3.capture3(env, RbConfig.ruby, "bin/fleet", *args, chdir: E2E::ROOT)
    [out, err, status]
  end

  define_method(:fleet_json) do |*args|
    out, err, status = fleet(*args)
    [JSON.parse(out), err, status]
  rescue JSON::ParserError
    raise E2E::Error, "fleet #{args.first} printed no JSON:\nstdout: #{out}\nstderr: #{err}"
  end

  # A gateway run: one echo tool call, then a text answer.
  define_method(:recorded_run) do
    fake_llm.load("name" => "replay-source", "responses" => [
                    { "tool_calls" => [{ "name" => "scripts__echo", "arguments" => { "text" => "replay me" } }],
                      "usage" => { "input_tokens" => 1200, "output_tokens" => 40 } },
                    { "match" => { "tool_result" => "REPLAY ME" }, "text" => "Echoed REPLAY ME.",
                      "usage" => { "input_tokens" => 1300, "output_tokens" => 20, "cache_read_tokens" => 1000 } }
                  ])
    reply = gateway.start_run("e2e", "e2e-echo", { "text" => "replay me" })
    expect(reply.status).to eq(202)
    run = wait_for_run(reply.body.fetch("run_id"))
    expect([run.status, run.turns, run.tool_calls]).to eq(["succeeded", 2, 1])
    run
  end

  # Records the run into the candidate's tests/cases with a rubric, and adds the judge's
  # scripted reply, as an author would.
  define_method(:record) do |run|
    out, err, status = fleet("record", run.run_id, "--database-url", stack.database_url, "--agent-dir", candidate,
                             "--name", "echo_replay", "--rubric", "The summary reports the echoed text")
    expect(status.exitstatus).to eq(0), "stderr: #{err}"
    path = File.join(candidate, "tests", "cases", "echo_replay.yaml")
    expect(out).to eq("wrote #{path}\n")
    doc = YAML.safe_load_file(path)
    doc["model"] << judge_reply
    File.write(path, YAML.dump(doc))
    doc
  end

  define_method(:eval_args) do |*extra|
    [candidate, "--json", "--temporal", stack.temporal_address, "--namespace", namespace,
     "--database-url", stack.database_url, "--fake-llm", stack.fake_llm_url, *extra]
  end

  it "records a completed run and replays it against a candidate, scored and stored" do
    run = recorded_run
    doc = record(run)
    expect(doc["trigger"]).to include("source" => "api", "payload" => { "text" => "replay me" })
    expect(doc["tools"]).to eq([{ "tool" => "scripts__echo", "arguments" => { "text" => "replay me" },
                                  "result" => transcript(run.run_id).find { |m| m.role == "tool" }.content }])
    expect(doc["baseline"]).to include("run_id" => run.run_id, "bundle_hash" => run.bundle_hash, "turns" => 2,
                                       "tool_calls" => 1, "cost_micros" => run.spend_usd_micros)
    expect(doc["model"].first(2).map { |r| r["usage"]["input_tokens"] }).to eq([1200, 1300])

    report, err, status = fleet_json("eval", *eval_args)
    expect(status.exitstatus).to eq(0), "stderr: #{err}\n#{JSON.pretty_generate(report)}"
    expect(report).to include("agent" => "e2e/e2e-echo", "mode" => "replay", "passed" => true)
    expect(report.fetch("cases").size).to eq(1)
    result = report.fetch("cases").first
    expect(result).to include("name" => "echo_replay", "passed" => true, "failures" => [], "status" => "succeeded",
                              "turns" => 2, "tool_calls" => 1, "score_bps" => 10_000, "unreplayed" => 0)
    # The recorded usage replays at the recorded price: the replay costs what the run did.
    expect(result["cost_micros"]).to eq(run.spend_usd_micros)
    expect(result["deltas"]).to eq("turns" => 0, "tool_calls" => 0, "cost_micros" => 0)
    expect(result["verdicts"]).to eq([{ "criterion" => 1, "text" => "The summary reports the echoed text",
                                        "pass" => true, "reason" => "it echoed" }])
    expect(fake_llm.requests.last.dig("body", "system").to_s).to include("fleet-judge")

    # The replay is a run of its own in the registry, on the candidate's workflow namespace.
    replay = wait_for_run(result.fetch("run_id"))
    expect([replay.status, replay.spend_usd_micros, replay.workflow_namespace])
      .to eq(["succeeded", run.spend_usd_micros, namespace])

    rows = store.releases.eval_results(agent, bundle_hash: report.fetch("bundle_hash"))
    expect(rows.map(&:to_h)).to contain_exactly(include(
                                                  "eval_id" => report.fetch("eval_id"), "case_name" => "echo_replay",
                                                  "mode" => "replay", "source_run_id" => run.run_id, "passed" => true,
                                                  "score_bps" => 10_000, "status" => "succeeded", "turns" => 2,
                                                  "cost_usd_micros" => run.spend_usd_micros,
                                                  "run_id" => replay.run_id
                                                ))
    expect(store.releases.eval_passed?(agent, report.fetch("bundle_hash"))).to be(true)
    expect(column_type("eval_results", "cost_usd_micros")).to eq("bigint")
  end

  it "replays tool results under a live model and compares it to the baseline" do
    run = recorded_run
    record(run)
    # The candidate's "live" model answers straight away and calls a tool the recording
    # never saw, then finishes; the judge fails the rubric.
    fake_llm.load("name" => "live-candidate", "responses" => [
                    { "match" => { "contains" => "fleet-judge" },
                      "text" => '{"verdicts":[{"criterion":1,"pass":false,"reason":"no echo"}]}' },
                    { "tool_calls" => [{ "name" => "scripts__echo", "arguments" => { "text" => "something else" } }] },
                    { "text" => "Done without the recorded echo." }
                  ])
    report, err, status = fleet_json("eval", *eval_args("--mode", "live", "--min-score", "50"))
    expect(status.exitstatus).to eq(1), "stderr: #{err}\n#{JSON.pretty_generate(report)}"
    expect(report.fetch("cases").size).to eq(1)
    result = report.fetch("cases").first
    expect(result).to include("status" => "succeeded", "turns" => 2, "tool_calls" => 1, "unreplayed" => 1,
                              "score_bps" => 0)
    # The expectations recorded from the source run fail: echo never ran successfully.
    expect(result["failures"]).to eq(["expected scripts__echo to be called"])
    row = store.releases.eval_results(agent, bundle_hash: report.fetch("bundle_hash"))
               .find { |r| r.eval_id == report.fetch("eval_id") }
    expect([row.mode, row.passed, row.score_bps]).to eq(["live", false, 0])
    expect(store.releases.eval_passed?(agent, report.fetch("bundle_hash"))).to be(false)
  end
end
