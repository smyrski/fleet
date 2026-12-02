# typed: false
# frozen_string_literal: true

require "support/ui_requests"

RSpec.describe "UI authentication", type: :request do
  include_context "with the ui runtime"

  it "answers 401 with a basic challenge when no credentials are sent" do
    get "/ui"
    expect(response).to have_http_status(:unauthorized)
    expect(response.headers["WWW-Authenticate"]).to eq('Basic realm="Fleet"')
    expect(response.body).to include("Sign in required")
    expect(response.body).not_to include('class="user"')
  end

  it "rejects a wrong bearer token, a wrong basic password, and unknown schemes" do
    get "/ui", headers: bearer("nope")
    expect(response).to have_http_status(:unauthorized)
    get "/ui", headers: basic("alice", "nope")
    expect(response).to have_http_status(:unauthorized)
    get "/ui", headers: { "Authorization" => "Basic #{['alice'].pack('m0')}" }
    expect(response).to have_http_status(:unauthorized)
    get "/ui", headers: { "Authorization" => "Digest abc" }
    expect(response).to have_http_status(:unauthorized)
  end

  it "accepts the bearer password as the operator and basic auth as the named user" do
    get "/ui", headers: bearer("ui-secret")
    expect(response).to have_http_status(:ok)
    expect(response.body).to include(">operator</span>")
    get "/ui", headers: as_alice
    expect(response).to have_http_status(:ok)
    expect(response.body).to include(">alice</span>")
    get "/ui", headers: basic("", "ui-secret")
    expect(response.body).to include(">operator</span>")
  end

  it "never authenticates when no password is configured" do
    Ui::Runtime.authenticator = Ui::PasswordAuthenticator.new(password: " ")
    get "/ui", headers: bearer("")
    expect(response).to have_http_status(:unauthorized)
  end

  it "builds the default authenticator from FLEET_UI_PASSWORD" do
    previous = ENV.fetch("FLEET_UI_PASSWORD", nil)
    ENV["FLEET_UI_PASSWORD"] = "from-env"
    Ui::Runtime.reset!
    get "/ui", headers: bearer("from-env")
    expect(response).to have_http_status(:ok)
  ensure
    ENV["FLEET_UI_PASSWORD"] = previous
  end
end
