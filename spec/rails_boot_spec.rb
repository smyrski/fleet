# typed: false
# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Rails application", type: :request do
  it "boots with the Fleet domain code loaded and answers the health route" do
    expect(Fleet::VERSION).to be_a(String)
    get "/healthz"
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to eq({ "status" => "ok" })
  end
end
