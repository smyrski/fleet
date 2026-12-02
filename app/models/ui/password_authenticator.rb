# typed: strict
# frozen_string_literal: true

require "rack/utils"

module Ui
  # Shared-password authentication: `Authorization: Bearer <password>` (scripts) or HTTP
  # Basic with any user name and the password (browsers). The basic user name becomes the
  # user id so approvals carry a human name; bearer callers are recorded as "operator".
  # Comparisons are constant time, and an empty configured password never authenticates.
  # The shared password is an operator credential: its users see every team.
  class PasswordAuthenticator < Authenticator
    extend T::Sig

    DEFAULT_USER = "operator"
    REALM = "Fleet"

    sig { params(password: T.nilable(String)).void }
    def initialize(password:)
      super()
      value = password.to_s.strip
      @password = T.let(value.empty? ? nil : value, T.nilable(String))
    end

    sig { override.params(request: ActionDispatch::Request).returns(T.nilable(User)) }
    def authenticate(request)
      password = @password
      header = request.authorization
      return nil if password.nil? || header.nil?

      scheme, value = header.split(" ", 2)
      case scheme.to_s.downcase
      when "bearer" then bearer(value.to_s, password)
      when "basic" then basic(value.to_s, password)
      end
    end

    sig { override.returns(String) }
    def challenge
      "Basic realm=\"#{REALM}\""
    end

    private

    sig { params(token: String, password: String).returns(T.nilable(User)) }
    def bearer(token, password)
      Rack::Utils.secure_compare(token.strip, password) ? User.new(id: DEFAULT_USER, via: "password") : nil
    end

    sig { params(encoded: String, password: String).returns(T.nilable(User)) }
    def basic(encoded, password)
      name, secret = encoded.strip.unpack1("m").to_s.split(":", 2)
      return nil unless secret && Rack::Utils.secure_compare(secret, password)

      id = name.to_s.strip
      User.new(id: id.empty? ? DEFAULT_USER : id, via: "password")
    end
  end
end
