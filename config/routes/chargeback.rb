# typed: false
# frozen_string_literal: true

# Chargeback (design §13 "Chargeback"): the API behind the `api` bearer secret, and the web
# UI's per-team statements under /ui behind Ui::Runtime.authenticator.
period = /\d{4}-\d{2}/
get "/api/chargeback/statements", to: "gateway/chargeback#statements"
get "/api/chargeback/periods", to: "gateway/chargeback#periods"
post "/api/chargeback/periods/:period/close", to: "gateway/chargeback#close", constraints: { period: period }

scope "/ui", module: "ui", as: "ui" do
  get "chargeback", to: "chargeback#index"
  get "chargeback/:team", to: "chargeback#show", as: :chargeback_team, constraints: { team: %r{[^/.]+} }
end
