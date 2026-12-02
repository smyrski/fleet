# typed: strict
# frozen_string_literal: true

module Ui
  # The authentication seam of the web UI (design §16 RBAC). An authenticator turns a request
  # into a `User` or nil. `PasswordAuthenticator` is the Phase 2 placeholder (one shared
  # password from FLEET_UI_PASSWORD, every team visible); `ProxyAuthenticator` signs users in
  # through OIDC with team-scoped access. `Ui::Runtime` picks one from the environment.
  class Authenticator
    extend T::Sig
    extend T::Helpers

    abstract!

    sig { abstract.params(request: ActionDispatch::Request).returns(T.nilable(User)) }
    def authenticate(request); end

    # The WWW-Authenticate challenge sent with a 401, so browsers can prompt.
    sig { abstract.returns(String) }
    def challenge; end
  end
end
