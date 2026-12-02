# typed: false
# frozen_string_literal: true

require "support/ui_requests"

RSpec.describe "GET /ui/runs/:run_id/blobs/:ref", type: :request do
  include_context "with the ui runtime"

  let(:ref) { store.put_blob("line 1\nline 2\n", content_type: "text/plain") }

  before do
    seed_run(run_id: "run_1")
    message("run_1", 0, "tool", content: "line 1 [output truncated]", tool_call_id: "call_1", content_ref: ref)
  end

  it "requires authentication" do
    get "/ui/runs/run_1/blobs/#{ref}"
    expect(response).to have_http_status(:unauthorized)
  end

  it "serves the bytes of a blob the run's transcript references as inline text" do
    get "/ui/runs/run_1/blobs/#{ref}", headers: as_alice
    expect(response).to have_http_status(:ok)
    expect(response.media_type).to eq("text/plain")
    expect(response.headers["Content-Disposition"]).to start_with("inline")
    expect(response.body).to eq("line 1\nline 2\n")
  end

  it "renders 404 for a ref the run does not reference, even when the blob exists" do
    other = store.put_blob("another run's output", content_type: "text/plain")
    get "/ui/runs/run_1/blobs/#{other}", headers: as_alice
    expect(response).to have_http_status(:not_found)
    expect(response.body).to include("unknown blob #{other} for run run_1")
    get "/ui/runs/run_1/blobs/blob:missing", headers: as_alice
    expect(response).to have_http_status(:not_found)
  end

  it "renders 404 for an unknown run and 403 for another team's run" do
    get "/ui/runs/run_x/blobs/#{ref}", headers: as_alice
    expect(response).to have_http_status(:not_found)
    get "/ui/runs/run_1/blobs/#{ref}", headers: as_oidc("eve@example.com", ["infra"])
    expect(response).to have_http_status(:forbidden)
  end
end
