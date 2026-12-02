# typed: false
# frozen_string_literal: true

require "support/ui_requests"

RSpec.describe "The run page's live investigation view", type: :request do
  include_context "with the ui runtime"

  let(:findings) do
    Fleet::Findings.normalize(
      "summary" => "api OOM after deploy", "status" => "root_cause_identified",
      "root_cause" => { "statement" => "v2.14 doubled the cache", "confidence" => 85,
                        "evidence" => [{ "source" => "toolu_1", "detail" => "heap 2x" }] },
      "impact" => "5% of checkouts failed",
      "hypotheses" => [{ "statement" => "node pressure", "confidence" => 10, "status" => "ruled_out" },
                       { "statement" => "bad deploy", "confidence" => 80, "status" => "confirmed" }],
      "timeline" => [{ "at" => "12:00Z", "event" => "deploy" }, { "event" => "alert" }],
      "action_items" => [{ "title" => "Roll back", "priority" => "p0", "kind" => "mitigation", "owner" => "oncall",
                           "status" => "done" },
                         { "title" => "Cap the cache", "priority" => "p2", "kind" => "prevention", "detail" => "d" }]
    )
  end

  define_method(:report) do |run_id, version_findings, key|
    store.streams.record_findings(run_id: run_id, idempotency_key: key, findings: version_findings, turn: 1,
                                  tool_call_id: "t", created_at: now)
  end

  define_method(:append) do |run_id, *events|
    store.streams.append(run_id, events.map { |k, p| Fleet::Registry::NewStreamEvent.new(kind: k, payload: p) },
                         now_ms: 1)
  end

  after { Ui::RunStream.slots = nil }

  describe "GET /ui/runs/:run_id/stream" do
    it "streams a finished run's events and ends, resuming after Last-Event-ID" do
      seed_run(status: "succeeded", finished_at: now)
      append("run_1", ["turn_started", { "turn" => 1 }], ["run_status", { "status" => "succeeded" }])
      get "/ui/runs/run_1/stream", headers: as_alice
      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq("text/event-stream")
      expect(response.headers["Cache-Control"]).to include("no-cache")
      expect(response.body).to include("id: 1\n", "id: 2\n", "event: end\ndata: {\"seq\":2}")

      get "/ui/runs/run_1/stream", headers: as_alice.merge("Last-Event-ID" => "1")
      expect(response.body).not_to include("id: 1\n")
      expect(response.body).to include("id: 2\n")
      get "/ui/runs/run_1/stream", params: { after: 2 }, headers: as_alice
      expect(response.body).not_to include("id: ")
    end

    it "is scoped to the user's teams like the run page" do
      seed_run(run_id: "run_other", agent: Factories.agent_ref(team: "infra", name: "reaper"), status: "running")
      get "/ui/runs/run_other/stream", headers: as_oidc("pat@example.com", ["payments"])
      expect(response).to have_http_status(:forbidden)
      expect(response.body).not_to include("retry:")
      get "/ui/runs/run_missing/stream", headers: as_oidc("pat@example.com", ["payments"])
      expect(response).to have_http_status(:not_found)
      get "/ui/runs/run_other/stream"
      expect(response).to have_http_status(:unauthorized)
    end

    it "asks the browser to come back later when every stream slot is taken" do
      seed_run(status: "succeeded")
      Ui::RunStream.slots = Ui::RunStream::Slots.new(1)
      Ui::RunStream.slots.acquire
      get "/ui/runs/run_1/stream", headers: as_alice
      expect(response.body).to eq("retry: 3000\n: busy\n\n")
    end

    it "stops quietly when the browser goes away" do
      seed_run(status: "running")
      allow_any_instance_of(Ui::RunStream).to receive(:run) # rubocop:disable RSpec/AnyInstance
        .and_raise(ActionController::Live::ClientDisconnected)
      get "/ui/runs/run_1/stream", headers: as_alice
      expect(response).to have_http_status(:ok)
      expect(Ui::RunStream.slots.acquire).to be(true) # the slot was given back
    end
  end

  describe "findings" do
    it "renders the latest findings with history on the run page and in the reloadable frame" do
      seed_run(status: "running")
      report("run_1", Fleet::Findings.normalize("summary" => "looking", "status" => "investigating"), "k1")
      report("run_1", findings, "k2")
      get "/ui/runs/run_1", headers: as_alice
      body = response.body
      expect(body).to include('data-controller="run-stream"', "/ui/runs/run_1/stream", "/ui/runs/run_1/findings")
      expect(body).to include("root cause identified", "v2.14 doubled the cache", 'value="85"', "85%")
      expect(body.index("bad deploy")).to be < body.index("node pressure") # confirmed first
      expect(body).to include("History (2 versions)", "v1", "investigating: looking", "Roll back", "oncall")
      expect(body).to include("prevention", "Cap the cache", "toolu_1", "12:00Z", "5% of checkouts failed")
      expect(body).to include("type=\"importmap\"", "run_stream_controller")

      get "/ui/runs/run_1/findings", headers: as_alice
      expect(response.body).to include('<turbo-frame id="run-findings"', "v2.14 doubled the cache")
      expect(response.body).not_to include("<html")
    end

    it "renders a finished run without the live view and says when nothing was reported" do
      seed_run(status: "succeeded", finished_at: now)
      get "/ui/runs/run_1", headers: as_alice
      expect(response.body).to include("No findings reported yet.")
      expect(response.body).not_to include('data-controller="run-stream"')
    end

    it "shows each run's findings on the runs list" do
      seed_run(run_id: "run_a", status: "succeeded")
      seed_run(run_id: "run_b", status: "running")
      long = Fleet::Findings.normalize("summary" => "s" * 200, "status" => "investigating")
      report("run_a", findings, "a1")
      report("run_b", long, "b1")
      seed_run(run_id: "run_c", status: "running")
      get "/ui/runs", headers: as_alice
      body = response.body
      expect(body).to include("<th>Findings</th>", "root cause identified: v2.14 doubled the cache (85%)")
      expect(body).to include("investigating: #{'s' * 117}…", "<td class=\"findings-cell\">—</td>")
    end
  end
end
