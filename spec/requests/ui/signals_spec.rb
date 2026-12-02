# typed: false
# frozen_string_literal: true

require "support/ui_requests"

RSpec.describe "POST /ui/runs/:run_id/signals/:name", type: :request do
  include_context "with the ui runtime"

  it "requires authentication" do
    post "/ui/runs/run_1/signals/pause"
    expect(response).to have_http_status(:unauthorized)
  end

  it "signals the run's workflow and redirects to the run with a notice" do
    seed_run(run_id: "run_1")
    stub_signal
    post "/ui/runs/run_1/signals/pause", headers: as_alice
    expect(response).to redirect_to("/ui/runs/run_1")
    expect(response).to have_http_status(:see_other)
    expect(client).to have_received(:workflow_handle).with(workflow_id_for("run_1"))
    expect(handle).to have_received(:signal).with("pause", {})
    audit = Registry::AuditEvent.where(kind: "run.signaled").sole.attributes
    expect(audit).to include("run_id" => "run_1", "actor" => "ui:alice")
    expect(JSON.parse(audit["detail"])).to eq("signal" => "pause", "workflow_id" => workflow_id_for("run_1"))
    follow_redirect!(headers: as_alice)
    expect(response.body).to include("Signal pause delivered to run run_1 by alice.")
  end

  it "reports a workflow that is no longer running" do
    seed_run(run_id: "run_1")
    stub_signal(delivered: false)
    post "/ui/runs/run_1/signals/cancel", headers: as_alice
    follow_redirect!(headers: as_alice)
    expect(response.body).to include("Signal cancel not delivered: the workflow for run run_1 is not running.")
  end

  it "reports runs without a workflow and unknown runs" do
    seed_run(run_id: "run_manual", workflow: false)
    post "/ui/runs/run_manual/signals/resume", headers: as_alice
    follow_redirect!(headers: as_alice)
    expect(response.body).to include("Signal resume not delivered: run run_manual has no workflow.")

    seed_run(run_id: "run_done", status: "succeeded")
    post "/ui/runs/run_done/signals/resume", headers: as_alice
    follow_redirect!(headers: as_alice)
    expect(response.body).to include("Signal resume not delivered: run run_done is succeeded.")

    post "/ui/runs/run_x/signals/resume", headers: as_alice
    expect(response).to have_http_status(:not_found)
    expect(response.body).to include("unknown run run_x")
  end

  it "refuses signals that have no button" do
    seed_run(run_id: "run_1")
    post "/ui/runs/run_1/signals/approval", headers: as_alice
    expect(response).to have_http_status(:not_found)
    expect(response.body).to include("unsupported signal approval")
  end
end

RSpec.describe Ui::RunSignals do
  it "refuses names the launcher does not know" do
    signals = described_class.new(store: Fleet::Registry::MemoryStore.new,
                                  launcher: instance_double(Fleet::Gateway::Launcher))
    expect { signals.deliver("run_1", "reboot", {}) }.to raise_error(described_class::Undeliverable,
                                                                     "unsupported signal reboot")
  end
end
