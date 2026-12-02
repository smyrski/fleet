# typed: strict
# frozen_string_literal: true

require "rack/utils"

module Ui
  # OIDC sign-in through an authenticating reverse proxy (oauth2-proxy or similar) that
  # completes the OIDC flow and forwards the identity as headers. The headers are trusted
  # only when the request also carries the proxy's shared secret, so a client that reaches
  # Rails directly cannot claim an identity. Groups are team names (design §16: transcripts
  # are visible to the team by default); members of the platform group see every team.
  class ProxyAuthenticator < Authenticator
    extend T::Sig

    SECRET_HEADER = "X-Fleet-Proxy-Secret"
    USER_HEADERS = %w[X-Forwarded-Preferred-Username X-Forwarded-Email X-Forwarded-User].freeze
    GROUPS_HEADER = "X-Forwarded-Groups"
    DEFAULT_PLATFORM_GROUP = "platform"

    sig { params(secret: T.nilable(String), platform_group: T.nilable(String)).void }
    def initialize(secret:, platform_group: nil)
      super()
      value = secret.to_s.strip
      @secret = T.let(value.empty? ? nil : value, T.nilable(String))
      group = platform_group.to_s.strip
      @platform_group = T.let(group.empty? ? DEFAULT_PLATFORM_GROUP : group, String)
    end

    sig { override.params(request: ActionDispatch::Request).returns(T.nilable(User)) }
    def authenticate(request)
      secret = @secret
      presented = request.headers[SECRET_HEADER]
      return nil if secret.nil? || presented.nil? || !Rack::Utils.secure_compare(presented.to_s, secret)

      id = USER_HEADERS.map { |h| request.headers[h].to_s.strip }.find { |v| !v.empty? }
      return nil if id.nil?

      groups = request.headers[GROUPS_HEADER].to_s.split(",").map(&:strip).reject(&:empty?).uniq
      User.new(id: id, via: "oidc", groups: groups, teams: groups.include?(@platform_group) ? nil : groups)
    end

    # Browsers cannot answer this challenge; the proxy in front signs them in.
    sig { override.returns(String) }
    def challenge
      "Bearer realm=\"#{PasswordAuthenticator::REALM}\""
    end
  end
end
