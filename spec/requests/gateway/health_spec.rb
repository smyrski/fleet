# typed: false
# frozen_string_literal: true

require "support/gateway_requests"

RSpec.describe "GET /healthz", type: :request do
  include_context "with the gateway runtime"

  it "answers ok without authentication and carries a request id" do
    get "/healthz"
    expect(response).to have_http_status(:ok)
    expect(json).to eq("status" => "ok")
    expect(response.headers["X-Request-Id"]).to be_present
  end

  it "echoes a caller-supplied request id" do
    get "/healthz", headers: { "X-Request-Id" => "req-123" }
    expect(response.headers["X-Request-Id"]).to eq("req-123")
  end
end
