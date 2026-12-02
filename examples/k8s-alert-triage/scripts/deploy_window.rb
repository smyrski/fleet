# typed: strict
# frozen_string_literal: true

require "json"
require "net/http"
require "time"
require "fleet/sdk"

# Exposed to the agent as the MCP tool `scripts__deploy_window` (design §9.4). The input
# schema is derived from the Sorbet sig and `description` by `Fleet::SDK.introspect`.
# Runs with the `github-app` credential injected as GITHUB_TOKEN.
class DeployWindow < Fleet::Tool
  extend T::Sig

  description "Return the deploy freeze status for a payments service and its most recent deploys."

  FREEZE_WINDOWS = T.let([
    { "name" => "weekend", "days" => [0, 6], "hours" => 0..23 },
    { "name" => "evening", "days" => [1, 2, 3, 4, 5], "hours" => 18..23 }
  ].freeze, T::Array[T::Hash[String, T.untyped]])

  REPO = "org/payments-api"

  sig { params(service: String, at_time: T.nilable(String)).returns(T::Hash[Symbol, T.untyped]) }
  def call(service:, at_time: nil)
    now = at_time.nil? ? Time.now.utc : Time.parse(at_time).utc
    freeze = FREEZE_WINDOWS.find { |w| w["days"].include?(now.wday) && w["hours"].cover?(now.hour) }
    { service: service, at: now.iso8601, frozen: !freeze.nil?, freeze: freeze&.fetch("name"),
      recent_deploys: recent_deploys(service, now) }
  end

  private

  # Deployments in the last six hours for the service's environment, newest first.
  sig { params(service: String, now: Time).returns(T::Array[T::Hash[String, String]]) }
  def recent_deploys(service, now)
    token = ENV.fetch("GITHUB_TOKEN", nil)
    return [] if token.nil?

    uri = URI("https://api.github.com/repos/#{REPO}/deployments?environment=#{service}&per_page=20")
    req = Net::HTTP::Get.new(uri, "Authorization" => "Bearer #{token}", "Accept" => "application/vnd.github+json")
    res = Net::HTTP.start(uri.host, uri.port, use_ssl: true) { |http| http.request(req) }
    return [] unless res.is_a?(Net::HTTPSuccess)

    JSON.parse(res.body).filter_map do |d|
      created = Time.parse(d["created_at"]).utc
      next if now - created > 6 * 3600

      { "sha" => d["sha"].to_s[0, 12], "created_at" => created.iso8601, "ref" => d["ref"].to_s }
    end
  end
end
