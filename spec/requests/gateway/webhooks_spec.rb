# typed: false
# frozen_string_literal: true

require "support/gateway_requests"

RSpec.describe "webhook ingress", type: :request do
  include_context "with the gateway runtime"

  let(:path) { "/webhooks/alertmanager/payments/k8s-alert-triage" }
  let(:firing) do
    { "receiver" => "fleet", "status" => "firing", "groupKey" => "g1",
      "alerts" => [{ "status" => "firing", "fingerprint" => "3f9a",
                     "labels" => { "alertname" => "PodDown", "severity" => "critical" } }] }.to_json
  end

  describe "POST /webhooks/alertmanager/:team/:agent" do
    before { register_agent }

    it "rejects missing, wrong, and foreign-source credentials" do
      post_json path, firing
      expect(response).to have_http_status(:unauthorized)
      expect(json).to eq("error" => "unauthorized")
      post_json path, firing, bearer("api-secret")
      expect(response).to have_http_status(:unauthorized)
      post_json path, firing, signed(firing, "hook-secret")
      expect(response).to have_http_status(:unauthorized)
    end

    it "starts one run per firing alert with a bearer token" do
      stub_start
      post_json path, firing, bearer("am-secret")
      expect(response).to have_http_status(:accepted)
      result = json["results"].first
      expect(result).to include("started" => true, "workflow_id" => "agent:payments/k8s-alert-triage:alert:3f9a")
      run = store.get_run(result["run_id"])
      expect(run.status).to eq("pending")
      expect(run.lineage.root_run_id).to eq(run.run_id)
      trigger = store.trigger_events.first
      expect(trigger.event.labels).to eq("alertname" => "PodDown", "severity" => "critical")
      expect(trigger.event.priority).to eq("critical")
      expect(trigger.event.caller.to_h).to eq("type" => "service", "id" => "alertmanager")
      expect(store.audit_for_run(run.run_id).map(&:kind)).to eq(["trigger_accepted"])
    end

    it "accepts an HMAC signature and passes the resolved plan and bundle to Temporal" do
      stub_start
      post_json path, firing, signed(firing, "am-secret")
      expect(response).to have_http_status(:accepted)
      expect(client).to have_received(:start_workflow) do |workflow, input, **options|
        expect(workflow).to eq("AgentRunWorkflow")
        expect(input["plan"]["bundle_hash"]).to eq("sha256:abc")
        expect(input["bundle_uri"]).to eq("file:///bundles/payments/k8s-alert-triage.tar")
        expect(input["trigger"]["dedupe_key"]).to eq("alert:3f9a")
        expect(options).to include(id: "agent:payments/k8s-alert-triage:alert:3f9a", task_queue: "brain",
                                   id_conflict_policy: Temporalio::WorkflowIDConflictPolicy::USE_EXISTING)
      end
    end

    it "deduplicates a repeated alert onto the running workflow" do
      stub_start
      post_json path, firing, bearer("am-secret")
      first_run = json["results"].first["run_id"]
      stub_start(owner: first_run)
      post_json path, firing, bearer("am-secret")
      expect(response).to have_http_status(:ok)
      expect(json["results"].first).to include("run_id" => first_run, "started" => false)
      expect(store.runs_for_agent(Factories.agent_ref, statuses: ["canceled"]).size).to eq(1)
    end

    it "signals trigger_update for resolved alerts instead of starting a run" do
      stub_signal
      body = JSON.parse(firing).tap { |b| b["alerts"].first["status"] = "resolved" }.to_json
      post_json path, body, bearer("am-secret")
      expect(response).to have_http_status(:ok)
      expect(json["results"].first).to include("signaled" => true,
                                               "workflow_id" => "agent:payments/k8s-alert-triage:alert:3f9a")
      expect(handle).to have_received(:signal).with("trigger_update", hash_including("alert"))
      expect(store.runs_for_agent(Factories.agent_ref)).to be_empty
    end

    it "ignores a resolved alert whose workflow is gone" do
      stub_signal(delivered: false)
      body = JSON.parse(firing).tap { |b| b["alerts"].first["status"] = "resolved" }.to_json
      post_json path, body, bearer("am-secret")
      expect(response).to have_http_status(:ok)
      expect(json["results"].first["signaled"]).to be(false)
    end

    it "returns 503 and records the rejection when max_parallel is reached" do
      store.create_run(Factories.run_record(run_id: "r1", status: "running"))
      store.create_run(Factories.run_record(run_id: "r2", status: "pending"))
      post_json path, firing, bearer("am-secret")
      expect(response).to have_http_status(:service_unavailable)
      expect(json["results"].first["error"]).to include("max_parallel (2) reached")
      expect(store.trigger_events.first.accepted).to be(false)
    end

    it "applies the alertmanager trigger's own max_parallel from the active version" do
      register_agent(triggers: [{ "type" => "alertmanager", "concurrency" => { "max_parallel" => 1 } }])
      stub_start
      post_json path, firing, bearer("am-secret")
      expect(response).to have_http_status(:accepted)
      other = JSON.parse(firing)
      other["alerts"].first["fingerprint"] = "77aa"
      post_json path, other.to_json, bearer("am-secret")
      expect(response).to have_http_status(:service_unavailable)
      expect(json["results"].first["error"]).to eq("max_parallel (1) reached for payments/k8s-alert-triage")
    end

    it "answers 404 for an agent without an active version" do
      post_json "/webhooks/alertmanager/payments/nope", firing, bearer("am-secret")
      expect(response).to have_http_status(:not_found)
      expect(json["error"]).to eq("agent payments/nope has no active version")
    end

    it "answers 400 for malformed payloads and empty batches with 200" do
      post_json path, "{not json", bearer("am-secret")
      expect(response).to have_http_status(:bad_request)
      expect(json).to eq("error" => "invalid JSON body")
      post_json path, '{"alerts": "x"}', bearer("am-secret")
      expect(response).to have_http_status(:bad_request)
      post_json path, "[1]", bearer("am-secret")
      expect(response).to have_http_status(:bad_request)
      post_json path, '{"alerts": []}', bearer("am-secret")
      expect(response).to have_http_status(:ok)
      expect(json).to eq("results" => [])
    end

    it "rate limits per source" do
      Fleet::Gateway::Runtime.rate_limiter = Fleet::Gateway::RateLimiter.new(per_minute: 1)
      stub_start
      post_json path, firing, bearer("am-secret")
      expect(response).to have_http_status(:accepted)
      post_json path, firing, bearer("am-secret")
      expect(response).to have_http_status(:too_many_requests)
      expect(json["error"]).to eq("rate limit exceeded for alertmanager")
    end

    it "answers 502 when Temporal cannot start the workflow, marking the run failed" do
      allow(client).to receive(:start_workflow).and_raise(Temporalio::Error, "unavailable")
      post_json path, firing, bearer("am-secret")
      expect(response).to have_http_status(:bad_gateway)
      expect(store.runs_for_agent(Factories.agent_ref, statuses: ["failed"]).size).to eq(1)
    end

    it "answers 500 without leaking details on unexpected errors" do
      allow(Fleet::Gateway::Runtime).to receive(:ingress).and_raise(RuntimeError, "secret detail")
      post_json path, firing, bearer("am-secret")
      expect(response).to have_http_status(:internal_server_error)
      expect(json).to eq("error" => "internal error")
    end
  end

  describe "POST /webhooks/grafana/:team/:agent" do
    let(:grafana) { "/webhooks/grafana/payments/k8s-alert-triage" }
    let(:alert) do
      { "status" => "firing", "fingerprint" => "c6ea", "values" => { "B" => 2.4 },
        "labels" => { "alertname" => "HighLatency", "severity" => "info" } }
    end
    let(:notification) do
      { "receiver" => "fleet", "status" => "firing", "orgId" => 1, "state" => "alerting", "title" => "[FIRING:1]",
        "version" => "1", "alerts" => [alert] }
    end

    before { register_agent }

    it "authenticates against the grafana secret only" do
      body = notification.to_json
      post_json grafana, body, bearer("am-secret")
      expect(response).to have_http_status(:unauthorized)
      stub_start
      post_json grafana, body, signed(body, "gf-secret")
      expect(response).to have_http_status(:accepted)
    end

    it "starts one run per firing alert and dedupes a repeat onto it" do
      stub_start
      post_json grafana, notification.to_json, bearer("gf-secret")
      expect(response).to have_http_status(:accepted)
      result = json["results"].first
      expect(result).to include("started" => true, "workflow_id" => "agent:payments/k8s-alert-triage:alert:c6ea")
      event = store.trigger_events.first.event
      expect(event.source).to eq("grafana")
      expect(event.priority).to eq("low")
      expect(event.payload).to include("orgId" => 1, "state" => "alerting", "title" => "[FIRING:1]")

      stub_start(owner: result["run_id"])
      post_json grafana, notification.to_json, bearer("gf-secret")
      expect(response).to have_http_status(:ok)
      expect(json["results"].first).to include("run_id" => result["run_id"], "started" => false)
    end

    it "signals the running workflow when the alert resolves" do
      stub_signal
      body = notification.merge("status" => "resolved", "alerts" => [alert.merge("status" => "resolved")]).to_json
      post_json grafana, body, bearer("gf-secret")
      expect(response).to have_http_status(:ok)
      expect(json["results"].first).to include("signaled" => true,
                                               "workflow_id" => "agent:payments/k8s-alert-triage:alert:c6ea")
      expect(handle).to have_received(:signal).with("trigger_update", hash_including("orgId" => 1, "alert" => anything))
      expect(store.runs_for_agent(Factories.agent_ref)).to be_empty
    end

    it "acknowledges and drops a resolve with no active run" do
      stub_signal(delivered: false)
      body = notification.merge("alerts" => [alert.merge("status" => "resolved")]).to_json
      post_json grafana, body, bearer("gf-secret")
      expect(response).to have_http_status(:ok)
      expect(json["results"].first["signaled"]).to be(false)
      expect(store.runs_for_agent(Factories.agent_ref)).to be_empty
      expect(store.trigger_events.first.accepted).to be(false)
    end
  end

  describe "POST /webhooks/generic/:team/:agent" do
    let(:generic) { "/webhooks/generic/payments/k8s-alert-triage" }
    let(:body) { { "order_id" => 42 }.to_json }

    before { register_agent }

    it "accepts only an HMAC signature" do
      post_json generic, body, bearer("hook-secret")
      expect(response).to have_http_status(:unauthorized)
      stub_start
      post_json generic, body, signed(body, "hook-secret")
      expect(response).to have_http_status(:accepted)
      event = store.trigger_events.first.event
      expect(event.source).to eq("generic")
      expect(event.payload).to eq("order_id" => 42)
      expect(event.dedupe_key).to eq("sha256:#{Digest::SHA256.hexdigest(body)}")
    end

    it "takes the dedupe key from the header when given" do
      stub_start
      post_json generic, body, signed(body, "hook-secret").merge("X-Fleet-Dedupe-Key" => "order:42")
      expect(json["workflow_id"]).to eq("agent:payments/k8s-alert-triage:order:42")
    end

    it "requires a JSON object body and bounds its size" do
      list = "[1,2]"
      post_json generic, list, signed(list, "hook-secret")
      expect(response).to have_http_status(:bad_request)
      expect(json["error"]).to eq("body must be a JSON object")
      huge = "{\"pad\":\"#{'x' * (1024 * 1024)}\"}"
      post_json generic, huge, signed(huge, "hook-secret")
      expect(response).to have_http_status(:content_too_large)
    end
  end

  describe "POST /webhooks/database/:team/:agent" do
    let(:path) { "/webhooks/database/payments/k8s-alert-triage" }
    let(:event) do
      { "id" => "evt_db_1", "dedupe_key" => "db:3:42", "poller" => "fleet-dbpoll:payments/k8s-alert-triage:3",
        "payload" => { "row" => { "id" => "42" } }, "labels" => { "mode" => "per_row" } }
    end

    before { register_agent }

    it "accepts a signed poller event and keeps its id and dedupe key" do
      body = event.to_json
      post_json path, body, bearer("db-secret")
      expect(response).to have_http_status(:unauthorized)
      stub_start
      post_json path, body, signed(body, "db-secret")
      expect(response).to have_http_status(:accepted)
      expect(json["workflow_id"]).to eq("agent:payments/k8s-alert-triage:db:3:42")
      recorded = store.trigger_events.first.event
      expect([recorded.id, recorded.source, recorded.caller.to_h, recorded.payload, recorded.labels])
        .to eq(["evt_db_1", "database", { "type" => "schedule", "id" => event["poller"] },
                { "row" => { "id" => "42" } }, { "mode" => "per_row" }])
    end

    it "applies the database trigger's own max_parallel, found by trigger_index" do
      version = store.find_agent_version(Factories.agent_ref)
      triggers = [{ "type" => "api" }, { "type" => "database", "concurrency" => { "max_parallel" => 1 } }]
      store.register_agent_version(Fleet::Registry::AgentVersionRecord.from_hash(
                                     version.to_h.merge("bundle_hash" => "sha256:db", "triggers" => triggers)
                                   ))
      stub_start
      first = event.merge("trigger_index" => 1).to_json
      post_json path, first, signed(first, "db-secret")
      expect(response).to have_http_status(:accepted)
      second = event.merge("id" => "evt_db_2", "dedupe_key" => "db:1:43", "trigger_index" => 1).to_json
      post_json path, second, signed(second, "db-secret")
      expect(response).to have_http_status(:service_unavailable)
      expect(json["error"]).to eq("max_parallel (1) reached for payments/k8s-alert-triage")
    end

    it "starts nothing for a re-sent event whose run already finished" do
      stub_start
      body = event.to_json
      post_json path, body, signed(body, "db-secret")
      first = json["run_id"]
      store.update_run(first, { status: "succeeded" })
      post_json path, body, signed(body, "db-secret")
      expect(response).to have_http_status(:ok)
      expect(json).to include("run_id" => first, "started" => false, "duplicate" => true)
      expect(client).to have_received(:start_workflow).once
      expect(store.trigger_events.map(&:to_h)).to contain_exactly(include("run_id" => first,
                                                                          "reason" => "duplicate_event"))
    end

    # The gateway that admitted evt_db_1 died before Temporal confirmed the start: the
    # pending run and its claimed receipt, `ago_ms` ago, and no workflow.
    define_method(:crash_window) do |ago_ms|
      record = Factories.run_record(run_id: "run_lost", trigger_id: "evt_db_1", status: "pending",
                                    workflow_id: "agent:payments/k8s-alert-triage:db:3:42")
      now_ms = Process.clock_gettime(Process::CLOCK_REALTIME, :millisecond)
      store.admit_run(record, max_parallel: 2, now_ms: now_ms - ago_ms, window_ms: 3_600_000)
    end

    it "restarts the run of a re-sent event whose start was never confirmed, once" do
      crash_window(60_000)
      stub_start
      body = event.to_json
      post_json path, body, signed(body, "db-secret")
      expect(response).to have_http_status(:ok)
      expect(json).to include("run_id" => "run_lost", "started" => true, "restarted" => true)
      expect(client).to have_received(:start_workflow)
        .with("AgentRunWorkflow", hash_including("run_id" => "run_lost"),
              hash_including(id: "agent:payments/k8s-alert-triage:db:3:42"))

      post_json path, body, signed(body, "db-secret")
      expect(response).to have_http_status(:ok)
      expect(json).to include("run_id" => "run_lost", "duplicate" => true, "started" => false)
      expect(json).not_to have_key("restarted")
      expect(client).to have_received(:start_workflow).once
    end

    it "asks the sender to retry while the admission's own start may still land" do
      crash_window(1_000)
      body = event.to_json
      post_json path, body, signed(body, "db-secret")
      expect(response).to have_http_status(:service_unavailable)
      expect(json).to include("error" => "start_in_progress", "run_id" => "run_lost")
    end

    it "requires the id, dedupe key, poller and payload" do
      [event.except("id"), event.merge("dedupe_key" => ""), event.merge("payload" => [1])].each do |bad|
        body = bad.to_json
        post_json path, body, signed(body, "db-secret")
        expect(response).to have_http_status(:bad_request)
      end
    end
  end

  describe "POST /webhooks/queue/:team/:agent" do
    let(:path) { "/webhooks/queue/payments/k8s-alert-triage" }
    let(:consumer) { "fleet-queue:payments/k8s-alert-triage:1" }
    let(:queue_url) { "https://sqs.eu-west-1.amazonaws.com/123456789012/orders" }
    let(:queue_trigger) do
      { "type" => "queue", "queue" => queue_url, "dedupe_key" => "{{ message.order.id }}",
        "concurrency" => { "max_parallel" => 1 } }
    end
    let(:message) do
      { "consumer" => consumer, "trigger_index" => 1, "message_id" => "m-1",
        "body" => { "order" => { "id" => "o-42" }, "amount" => 5 }.to_json,
        "attributes" => { "ApproximateReceiveCount" => "1" }, "message_attributes" => { "tenant" => "acme" } }
    end

    before { register_agent(triggers: [{ "type" => "api" }, queue_trigger]) }

    define_method(:post_message) do |body = message|
      raw = body.to_json
      post_json path, raw, signed(raw, "q-secret")
    end

    it "maps a signed message into an event keyed by the trigger's dedupe key" do
      stub_start
      raw = message.to_json
      post_json path, raw, signed(raw, "db-secret")
      expect(response).to have_http_status(:unauthorized)
      post_message
      expect(response).to have_http_status(:accepted)
      expect(json["workflow_id"]).to eq("agent:payments/k8s-alert-triage:queue:1:o-42")
      recorded = store.trigger_events.first.event
      expect(recorded.id).to eq("evt_q_#{Digest::SHA256.hexdigest("#{consumer}\nqueue:1:o-42")[0, 32]}")
      expect([recorded.source, recorded.caller.to_h, recorded.labels])
        .to eq(["queue", { "type" => "service", "id" => consumer }, { "consumer" => consumer }])
      expect(recorded.payload).to eq(
        "consumer" => consumer, "queue" => queue_url, "message_id" => "m-1",
        "message" => { "order" => { "id" => "o-42" }, "amount" => 5 },
        "attributes" => { "ApproximateReceiveCount" => "1" }, "message_attributes" => { "tenant" => "acme" }
      )
    end

    it "starts one run for a second message with the same dedupe key, even after the first run finished" do
      stub_start
      post_message
      first = json["run_id"]
      store.update_run(first, { status: "succeeded" })
      post_message(message.merge("message_id" => "m-2"))
      expect(response).to have_http_status(:ok)
      expect(json).to include("run_id" => first, "duplicate" => true)
      expect(client).to have_received(:start_workflow).once
    end

    it "applies the queue trigger's max_parallel" do
      stub_start
      post_message
      post_message(message.merge("body" => { "order" => { "id" => "o-43" } }.to_json))
      expect(response).to have_http_status(:service_unavailable)
      expect(json["error"]).to eq("max_parallel (1) reached for payments/k8s-alert-triage")
    end

    it "records a message the trigger cannot map as rejected and answers 422" do
      [["not json", "message body is not valid JSON"], ["[1]", "message body is not a JSON object"],
       [{ "order" => {} }.to_json, "dedupe_key references message.order.id, which the message does not carry"]]
        .each_with_index do |(body, reason), i|
          post_message(message.merge("message_id" => "bad-#{i}", "body" => body))
          expect(response).to have_http_status(:unprocessable_content)
          expect(json["error"]).to eq("invalid_message: #{reason}")
          event = store.trigger_events.find { |e| e.event.dedupe_key == "queue:1:invalid:bad-#{i}" }
          expect([event.accepted, event.reason, event.event.payload["body"]])
            .to eq([false, "invalid_message: #{reason}", body])
        end
      expect(store.runs_for_agent(Factories.agent_ref)).to be_empty
    end

    it "uses the message id without a dedupe key, and the body as text for format: text" do
      register_agent(triggers: [{ "type" => "queue", "queue" => queue_url, "format" => "text" }])
      stub_start
      post_message(message.merge("trigger_index" => 0, "body" => "plain words"))
      expect(response).to have_http_status(:accepted)
      event = store.trigger_events.first.event
      expect([event.dedupe_key, event.payload["message"]]).to eq(["queue:0:m-1", "plain words"])
    end

    it "answers 404 for an index that is not a queue trigger and 400 for a malformed hand-over" do
      [0, 7, "1", -1].each do |index|
        post_message(message.merge("trigger_index" => index))
        expect(response).to have_http_status(:not_found)
      end
      [message.except("consumer"), message.merge("body" => ""), message.merge("message_id" => 5)].each do |bad|
        post_message(bad)
        expect(response).to have_http_status(:bad_request)
      end
    end
  end
end
