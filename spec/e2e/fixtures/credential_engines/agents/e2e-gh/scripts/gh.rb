# typed: strict
# frozen_string_literal: true

require "digest"
require "json"
require "net/http"
require "fleet/sdk"

# Exposed as `scripts__gh`: lists the repositories the leased GitHub installation token
# covers at the API FLEET_E2E_GITHUB_API names, asks git's credential helper for github.com,
# and reports the token's digest and the names of the variables the call got.
class Gh < Fleet::Tool
  extend T::Sig

  description "List the repositories this call's GitHub token covers."
  credentials ["gh-read"]

  sig { params(api: String).returns(T::Hash[Symbol, T.untyped]) }
  def call(api:)
    token = ENV.fetch("GH_TOKEN", "")
    { repos: repos(api, token), sha256: Digest::SHA256.hexdigest(token), git: git?(token), env: ENV.keys.sort }
  end

  private

  sig { params(api: String, token: String).returns(String) }
  def repos(api, token)
    uri = URI("#{api}/installation/repositories")
    request = Net::HTTP::Get.new(uri)
    request["Authorization"] = "token #{token}"
    response = Net::HTTP.start(uri.host.to_s, uri.port) { |http| http.request(request) }
    return "HTTP#{response.code}" unless response.code == "200"

    JSON.parse(response.body.to_s).fetch("repositories").map { |repo| repo.fetch("full_name") }.join(",")
  end

  sig { params(token: String).returns(T::Boolean) }
  def git?(token)
    filled = IO.popen(%w[git credential fill], "r+", err: File::NULL) do |io|
      io.write("protocol=https\nhost=github.com\n\n")
      io.close_write
      io.read
    end
    filled.to_s.lines.map(&:chomp).include?("password=#{token}")
  end
end
