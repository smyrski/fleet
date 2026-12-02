# typed: false
# frozen_string_literal: true

require "fileutils"
require "net/http"
require "tmpdir"
require "yaml"
require_relative "support/probe_mcp_server"

# The run page's live investigation view (design §17) on the real stack: the brain streams
# the fake LLM's Anthropic SSE reply into Postgres (run_stream_events), the Rails server
# serves it as Server-Sent Events by polling that table, and nothing depends on a process
# staying up. An SSE client here reads the endpoint exactly as a browser's EventSource
# would: frames with `id:`, reconnecting with Last-Event-ID.
#
# The agent (spec/e2e/fixtures/live_view/agents/e2e-live) reports findings twice and files
# an investigation write-up. It is built against a copy of the platform catalog whose
# notion entry points at a probe MCP server in this process, so the write-up's arguments,
# filled from the findings by the workflow, can be read back.
RSpec.describe "Live investigation view end to end", :e2e do
  let(:probes) do
    E2E::ProbeMcpServer.new(["notion"], tools: { "notion" => { "create_writeup" => "filed https://notion.test/p1" } })
                       .start
  end
  let(:member) { as_user("lee@example.com", ["e2e"]) }
  let(:outsider) { as_user("sam@example.com", ["payments"]) }
  let(:turn1_text) do
    (["Investigating the alert. The api pods restarted at 12:01; checking their memory next."] * 2).join(" ")
  end
  let(:turn2_text) { "Memory doubled after the v2.14 deploy, which is the root cause. Filing the write-up." }

  after { probes.stop }

  define_method(:as_user) do |user, groups|
    { "X-Fleet-Proxy-Secret" => E2E::Stack::UI_PROXY_SECRET, "X-Forwarded-Email" => user,
      "X-Forwarded-Groups" => groups.join(",") }
  end

  # Builds e2e-live against the platform catalog with notion served by the probe (and no
  # credential, so no Vault), and deploys it the way Deployments.register does.
  define_method(:deploy_live_agent) do
    catalog = Fleet::Controller::Catalog.load(nil, builtin_dir: live_catalog_dir)
    path = File.expand_path("fixtures/live_view/agents/e2e-live", __dir__)
    result = Fleet::Controller::Bundle.build(path, catalog, out_dir: stack.bundle_root)
    plan = Fleet::Contracts::RunPlan.from_hash(result.manifest.fetch("plan"))
    record = Fleet::Registry::AgentVersionRecord.new(
      team: plan.agent.team, name: plan.agent.name, bundle_hash: result.bundle_hash,
      bundle_uri: "file://#{result.bundle_path}", plan: plan, triggers: [{ "type" => "api" }],
      created_at: Time.now.utc.iso8601
    )
    Fleet::Rollout::Manager.new(store: store).deploy(record, Fleet::Registry::RolloutSpec.new, actor: "e2e")
  end

  # A copy of the platform catalog whose notion entry points at the probe server.
  define_method(:live_catalog_dir) do
    catalog_dir = File.join(stack.work_dir, "live_view_catalog")
    FileUtils.rm_rf(catalog_dir)
    FileUtils.cp_r(Fleet::Controller::Catalog::BUILTIN_DIR, catalog_dir)
    notion = File.join(catalog_dir, "notion.yaml")
    doc = YAML.safe_load_file(notion)
    doc["spec"].merge!("url" => probes.url_for("notion"), "transport" => "streamable")
    doc["spec"].delete("credentials")
    doc["spec"].delete("command")
    File.write(notion, YAML.dump(doc))
    catalog_dir
  end

  define_method(:findings_v1) do
    { "summary" => "api pods restarting; looking at memory", "status" => "investigating",
      "hypotheses" => [{ "statement" => "bad deploy", "confidence" => 40, "status" => "open" },
                       { "statement" => "node pressure", "confidence" => 30, "status" => "open" }] }
  end

  define_method(:findings_v2) do
    { "summary" => "v2.14 doubled the api cache and the pods ran out of memory",
      "status" => "root_cause_identified", "impact" => "checkout errors for 20 minutes",
      "hypotheses" => [{ "statement" => "bad deploy", "confidence" => 90, "status" => "confirmed",
                         "evidence" => [{ "source" => "toolu_echo", "detail" => "heap 2x after 12:00" }] },
                       { "statement" => "node pressure", "confidence" => 5, "status" => "ruled_out" }],
      "root_cause" => { "statement" => "v2.14 doubled the cache", "confidence" => 90,
                        "evidence" => [{ "source" => "toolu_echo", "detail" => "heap 2x after 12:00" }] },
      "timeline" => [{ "at" => "12:00Z", "event" => "v2.14 deployed" }, { "at" => "12:01Z", "event" => "OOM kills" }],
      "action_items" => [{ "title" => "Roll back v2.14", "priority" => "p0", "kind" => "mitigation" },
                         { "title" => "Cap the cache size", "priority" => "p2", "kind" => "prevention",
                           "owner" => "api team" }] }
  end

  # The fake LLM's three turns for a run whose trigger carries `marker`. The first reply
  # streams with `first_stream`; `retry_first` adds the same reply again, unpaused, for a
  # retried model call.
  define_method(:script) do |marker, first_stream:, retry_first: false|
    first = { "match" => { "contains" => marker }, "text" => turn1_text, "stream" => first_stream,
              "tool_calls" => [{ "name" => "report_findings", "arguments" => findings_v1 },
                               { "id" => "toolu_echo", "name" => "scripts__echo",
                                 "arguments" => { "text" => "api memory" } }] }
    responses = [first]
    responses << first.merge("stream" => { "chunk_chars" => 8 }) if retry_first
    responses << { "match" => { "tool" => "scripts__echo" }, "text" => turn2_text, "stream" => { "chunk_chars" => 8 },
                   "tool_calls" => [{ "name" => "report_findings", "arguments" => findings_v2 },
                                    { "name" => "notion__create_writeup",
                                      "arguments" => { "fields" => { "title" => "api OOM after v2.14",
                                                                     "service" => "api", "severity" => "high",
                                                                     "actions_taken" => ["none"] } } }] }
    responses << { "match" => { "tool" => "notion__create_writeup" }, "text" => "Filed. Done." }
    fake_llm.load("name" => "live-view-#{marker}", "responses" => responses)
  end

  # Reads /ui/runs/:id/stream like an EventSource until `stop` says so (or the stream ends).
  # Returns [status, events]; each event is {id:, kind:, data:} or {kind: "end"}.
  define_method(:sse) do |run_id, headers, last_id: nil, stop: ->(_events) { false }|
    uri = URI("#{stack.gateway_url}/ui/runs/#{run_id}/stream")
    events = []
    status = nil
    catch(:stop) do
      Net::HTTP.start(uri.host, uri.port, read_timeout: 60) do |http|
        request = Net::HTTP::Get.new(uri)
        headers.each { |k, v| request[k] = v }
        request["Last-Event-ID"] = last_id.to_s if last_id
        http.request(request) do |response|
          status = response.code.to_i
          read_events(response, events, stop)
        end
      end
    end
    [status, events]
  end

  # Splits the body into SSE frames as it arrives; throws :stop at `end` or when `stop` says so.
  define_method(:read_events) do |response, events, stop|
    buffer = +""
    response.read_body do |chunk|
      buffer << chunk
      while (cut = buffer.index("\n\n"))
        event = parse_frame(buffer.slice!(0, cut + 2))
        next if event.nil?

        events << event
        throw :stop if event[:kind] == "end" || stop.call(events)
      end
    end
  end

  define_method(:parse_frame) do |frame|
    lines = frame.split("\n")
    return { kind: "end" } if lines.include?("event: end")

    id = lines.find { |l| l.start_with?("id: ") }&.delete_prefix("id: ")
    data = lines.find { |l| l.start_with?("data: ") }&.delete_prefix("data: ")
    return nil if id.nil? || data.nil?

    parsed = JSON.parse(data)
    { id: Integer(id), kind: parsed.fetch("kind"), attempt: parsed["attempt"], payload: parsed.fetch("payload") }
  end

  # The model text the browser ends up showing per attempt, after the abandon rules.
  define_method(:shown_text) do |events|
    abandoned = events.select { |e| e[:kind] == "attempt_abandoned" }.map { |e| e[:payload]["attempt"] }
    gone = ->(attempt) { abandoned.any? { |a| attempt == a || attempt.to_s.start_with?("#{a}.") } }
    events.select { |e| e[:kind] == "text_delta" && !gone.call(e[:attempt]) }
          .group_by { |e| e[:attempt] }.transform_values { |list| list.sum("") { |e| e[:payload]["text"] } }
  end

  define_method(:start) do |marker|
    reply = gateway.start_run("e2e", "e2e-live", { "text" => "live view #{marker}" })
    expect(reply.status).to eq(202)
    [reply.body.fetch("run_id"), reply.body.fetch("workflow_id")]
  end

  define_method(:assistant_texts) do |run_id|
    transcript(run_id).select { |m| m.role == "assistant" }.map(&:content)
  end

  it "streams the model's text and tool calls, resumes after a disconnect, shows findings and fills the write-up" do
    deploy_live_agent
    script("LIVE-A", first_stream: { "chunk_chars" => 4, "pause_after_chars" => 40, "pause_gate" => "live-a" })
    run_id, workflow_id = start("LIVE-A")

    # Mid-reply: the first frames arrive while the model is still writing (paused at 40 chars).
    status, first = sse(run_id, member, stop: ->(events) { events.any? { |e| e[:kind] == "text_delta" } })
    expect(status).to eq(200)
    expect(first.pluck(:kind)).to include("turn_started", "text_delta")
    expect(store.get_run(run_id).status).to eq("running")

    # Another team cannot read the stream.
    forbidden, = sse(run_id, outsider)
    expect(forbidden).to eq(403)

    fake_llm.open_gate("live-a")
    expect(wait_for_workflow(workflow_id)["status"]).to eq("succeeded")
    _, rest = sse(run_id, member, last_id: first.last[:id])
    expect(rest.last[:kind]).to eq("end")
    frames = first + rest.reject { |e| e[:kind] == "end" }

    # In order, nothing twice, nothing missed: the last id is the stream's last seq.
    ids = frames.pluck(:id)
    expect(ids).to eq(ids.uniq.sort)
    expect(rest.first[:id]).to be > first.last[:id]
    expect(ids.last).to eq(store.streams.after(run_id, after_seq: 0, limit: 1_000).last.seq)
    expect(shown_text(frames).values).to eq([turn1_text, turn2_text, "Filed. Done."])
    expect(assistant_texts(run_id)).to eq([turn1_text, turn2_text, "Filed. Done."])
    kinds = frames.pluck(:kind)
    expect(kinds).to include("turn_completed", "tool_call_started", "tool_result", "run_status")
    expect(kinds.count("findings_updated")).to eq(2)
    echo = frames.find { |e| e[:kind] == "tool_result" && e[:payload]["name"] == "scripts__echo" }
    expect(echo[:payload]["preview"]).to include("API MEMORY")
    expect(frames.last[:payload]).to include("status" => "succeeded")

    # The latest findings, with their history, on the run page and its findings frame.
    versions = store.streams.findings(run_id)
    expect(versions.map { |v| v.findings["status"] }).to eq(%w[investigating root_cause_identified])
    panel = gateway.get("/ui/runs/#{run_id}/findings", headers: member).raw
    expect(panel).to include("v2.14 doubled the cache", "History (2 versions)", "Roll back v2.14", "api team")
    page = gateway.get("/ui/runs/#{run_id}", headers: member).raw
    expect(page).to include("root cause identified", "Filed. Done.")
    expect(page).not_to include(%(data-controller="run-stream")) # finished: rendered from the registry, no stream
    list = gateway.get("/ui/runs?team=e2e", headers: member).raw
    expect(list).to include("root cause identified: v2.14 doubled the cache (90%)")
    expect(gateway.get("/ui/runs/#{run_id}/findings", headers: outsider).status).to eq(403)

    # The write-up the workflow sent: the model's own fields, the rest from the findings.
    call = probes.requests.find { |r| r.rpc_method == "tools/call" && r.tool == "create_writeup" }
    expect(call.arguments["template"]).to eq("investigation")
    fields = call.arguments["fields"]
    expect(fields).to include("title" => "api OOM after v2.14", "actions_taken" => ["none"],
                              "summary" => findings_v2["summary"], "impact" => "checkout errors for 20 minutes",
                              "root_cause" => "v2.14 doubled the cache (confidence 90%)",
                              "timeline" => ["12:00Z — v2.14 deployed", "12:01Z — OOM kills"],
                              "evidence" => ["toolu_echo: heap 2x after 12:00"])
    expect(fields["follow_ups"]).to eq(["[p0, mitigation] Roll back v2.14",
                                        "[p2, prevention] Cap the cache size (owner: api team)"])
  end

  it "discards the partial reply of a model call whose brain was killed, and streams its retry" do
    deploy_live_agent
    script("LIVE-B", first_stream: { "chunk_chars" => 4, "pause_after_chars" => 32, "pause_gate" => "never-b" },
                     retry_first: true)
    run_id, workflow_id = start("LIVE-B")
    E2E.wait_until(timeout_ms: 60_000, message: "the first reply to start streaming") do
      store.streams.after(run_id, after_seq: 0, limit: 100).any? { |e| e.kind == "text_delta" }
    end

    stack.restart_process("brain")
    expect(wait_for_workflow(workflow_id, timeout_ms: 180_000)["status"]).to eq("succeeded")

    _, frames = sse(run_id, member)
    abandoned = frames.find { |e| e[:kind] == "attempt_abandoned" && e[:payload]["reason"] == "retried" }
    expect(abandoned[:payload]["attempt"]).to end_with(":1")
    partial = frames.select do |e|
      e[:kind] == "text_delta" && e[:attempt].start_with?("#{abandoned[:payload]['attempt']}.")
    end
    expect(partial).not_to be_empty
    expect(turn1_text).to start_with(partial.sum("") { |e| e[:payload]["text"] })
    retried = frames.find { |e| e[:kind] == "turn_started" && e[:attempt].end_with?(":2.1") }
    expect(retried[:payload]["turn"]).to eq(1)
    # What the page shows is the retry's text once, and the transcript holds one copy of each turn.
    expect(shown_text(frames).values).to eq([turn1_text, turn2_text, "Filed. Done."])
    expect(assistant_texts(run_id).size).to eq(3)
    expect(assistant_texts(run_id).first).to eq(turn1_text)
  end

  it "catches a reconnecting client up after the Rails server restarts mid-run" do
    deploy_live_agent
    script("LIVE-C", first_stream: { "chunk_chars" => 4, "pause_after_chars" => 40, "pause_gate" => "live-c" })
    run_id, workflow_id = start("LIVE-C")
    _, first = sse(run_id, member, stop: ->(events) { events.any? { |e| e[:kind] == "text_delta" } })

    stack.kill_process("rails")
    fake_llm.open_gate("live-c") # the run goes on, and streams, while no server is up
    expect(wait_for_workflow(workflow_id)["status"]).to eq("succeeded")
    stack.start_process_again("rails")

    _, rest = sse(run_id, member, last_id: first.last[:id])
    frames = first + rest.reject { |e| e[:kind] == "end" }
    ids = frames.pluck(:id)
    expect(ids).to eq(ids.uniq.sort)
    expect(rest.last[:kind]).to eq("end")
    expect(shown_text(frames).values).to eq([turn1_text, turn2_text, "Filed. Done."])
  end
end
