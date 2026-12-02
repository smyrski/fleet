# typed: strict
# frozen_string_literal: true

require "digest"
require "json"
require "openssl"
require "securerandom"
require "time"
require "sorbet-runtime"
require "fleet/github_app/jwt"

module Fleet
  module Testing
    # A Rack stand-in for the slice of the GitHub REST API a GitHub App uses to mint
    # installation tokens, for end-to-end tests (docs/e2e.md). Point FLEET_GITHUB_API_URL at
    # it. App endpoints take `Authorization: Bearer <app JWT>`, verified against the app's
    # public key (else 401); token endpoints take `Authorization: token <installation token>`.
    #
    #   GET    /repos/:owner/:repo/installation       {"id"} of the owner's installation, else 404
    #   POST   /app/installations/:id/access_tokens   201 {"token", "expires_at", "permissions",
    #                                                 "repositories"}: exactly the requested
    #                                                 repositories (names) and permissions,
    #                                                 which must be named (422 otherwise)
    #   GET    /installation/repositories             the repositories a live token covers
    #   DELETE /installation/token                    revokes the token: 204, or 401 if not live
    #
    # Control endpoints, used by specs:
    #   GET  /_fake/tokens   every token issued, oldest first: {"seq", "installation_id",
    #                        "repositories", "permissions", "sha256" (of the token), "revoked"}
    #   POST /_fake/reset    forget tokens
    #   GET  /_fake/health
    module FakeGithub
      class App
        extend T::Sig

        Env = T.type_alias { T::Hash[String, T.untyped] }
        RackResponse = T.type_alias { [Integer, T::Hash[String, String], T::Array[String]] }
        Clock = T.type_alias { T.proc.returns(Integer) }

        TOKEN_LIFETIME_MS = 3_600_000
        WALL_MS = T.let(-> { Integer(Process.clock_gettime(Process::CLOCK_REALTIME, :millisecond)) }, Clock)

        sig do
          params(public_key: OpenSSL::PKey::RSA, app_id: String, installations: T::Hash[String, Integer],
                 clock: Clock).void
        end
        def initialize(public_key:, app_id:, installations:, clock: WALL_MS)
          @public_key = public_key
          @app_id = app_id
          @installations = installations
          @clock = clock
          @mutex = T.let(Mutex.new, Mutex)
          @tokens = T.let([], T::Array[T::Hash[String, T.untyped]])
        end

        # Every issued token's record, without the token itself.
        sig { returns(T::Array[T::Hash[String, T.untyped]]) }
        def tokens
          @mutex.synchronize { @tokens.map { |t| t.except("token", "expires_at_ms") } }
        end

        # What a live installation token in an Authorization header (`token <t>` or
        # `Bearer <t>`) covers, {"repositories" => names, "permissions" => {...}}, for a fake of
        # the REST API the token is used on; nil for a token that is not live.
        sig { params(authorization: String).returns(T.nilable(T::Hash[String, T.untyped])) }
        def scope_of(authorization)
          record = find_live(authorization.sub(/\A(?:token|Bearer) /, ""))
          record && { "repositories" => record["repositories"], "permissions" => record["permissions"] }
        end

        sig { params(env: Env).returns(RackResponse) }
        def call(env)
          method = env["REQUEST_METHOD"].to_s
          path = env["PATH_INFO"].to_s
          auth = env["HTTP_AUTHORIZATION"].to_s
          case [method, path]
          in ["GET", "/_fake/tokens"] then json(200, { "tokens" => tokens })
          in ["POST", "/_fake/reset"] then reset
          in ["GET", "/_fake/health"] then json(200, { "ok" => true })
          in ["GET", %r{\A/repos/([^/]+)/([^/]+)/installation\z}] then app(auth) { installation(path) }
          in ["POST", %r{\A/app/installations/(\d+)/access_tokens\z}] then app(auth) { mint(path, env) }
          in ["GET", "/installation/repositories"] then repositories(auth)
          in ["DELETE", "/installation/token"] then revoke(auth)
          else json(404, { "message" => "Not Found" })
          end
        end

        private

        sig { params(auth: String, blk: T.proc.returns(RackResponse)).returns(RackResponse) }
        def app(auth, &blk)
          claims = Fleet::GithubApp::Jwt.verify(auth.delete_prefix("Bearer "), public_key: @public_key,
                                                                               now_ms: @clock.call)
          return json(401, { "message" => "A JSON web token could not be decoded" }) unless
            auth.start_with?("Bearer ") && claims && claims["iss"].to_s == @app_id

          blk.call
        end

        sig { params(path: String).returns(RackResponse) }
        def installation(path)
          owner = path.split("/")[2].to_s
          id = @installations[owner]
          return json(404, { "message" => "Not Found" }) if id.nil?

          json(200, { "id" => id, "account" => { "login" => owner } })
        end

        sig { params(path: String, env: Env).returns(RackResponse) }
        def mint(path, env)
          id = Integer(path.split("/")[3])
          return json(404, { "message" => "Not Found" }) unless @installations.value?(id)

          body = JSON.parse(env["rack.input"].read.to_s)
          repos = body["repositories"]
          permissions = body["permissions"]
          unless repos.is_a?(Array) && !repos.empty? && permissions.is_a?(Hash) && !permissions.empty?
            return json(422, { "message" => "fake GitHub requires named repositories and permissions" })
          end

          json(201, issue(id, repos.map(&:to_s), permissions.transform_values(&:to_s)))
        rescue JSON::ParserError
          json(400, { "message" => "Problems parsing JSON" })
        end

        sig do
          params(id: Integer, repos: T::Array[String], permissions: T::Hash[String, String])
            .returns(T::Hash[String, T.untyped])
        end
        def issue(id, repos, permissions)
          token = "ghs_fake#{SecureRandom.hex(16)}"
          expires_ms = @clock.call + TOKEN_LIFETIME_MS
          owner = T.must(@installations.key(id))
          @mutex.synchronize do
            @tokens << { "seq" => @tokens.size + 1, "installation_id" => id, "repositories" => repos,
                         "permissions" => permissions, "sha256" => Digest::SHA256.hexdigest(token),
                         "revoked" => false, "token" => token, "expires_at_ms" => expires_ms }
          end
          { "token" => token, "expires_at" => Time.at(expires_ms / 1000).utc.iso8601, "permissions" => permissions,
            "repositories" => repos.map { |name| { "name" => name, "full_name" => "#{owner}/#{name}" } } }
        end

        sig { params(auth: String).returns(RackResponse) }
        def repositories(auth)
          record = live(auth)
          return json(401, { "message" => "Bad credentials" }) if record.nil?

          owner = T.must(@installations.key(record["installation_id"]))
          repos = record["repositories"].map { |name| { "name" => name, "full_name" => "#{owner}/#{name}" } }
          json(200, { "total_count" => repos.size, "repositories" => repos })
        end

        sig { params(auth: String).returns(RackResponse) }
        def revoke(auth)
          record = live(auth)
          return json(401, { "message" => "Bad credentials" }) if record.nil?

          @mutex.synchronize { record["revoked"] = true }
          [204, {}, []]
        end

        # The record of a token that is issued, unrevoked and unexpired.
        sig { params(auth: String).returns(T.nilable(T::Hash[String, T.untyped])) }
        def live(auth)
          return nil unless auth.start_with?("token ")

          find_live(auth.delete_prefix("token "))
        end

        sig { params(token: String).returns(T.nilable(T::Hash[String, T.untyped])) }
        def find_live(token)
          now = @clock.call
          @mutex.synchronize do
            @tokens.find { |t| t["token"] == token && !t["revoked"] && now < t["expires_at_ms"] }
          end
        end

        sig { returns(RackResponse) }
        def reset
          @mutex.synchronize { @tokens = [] }
          json(200, { "reset" => true })
        end

        sig { params(status: Integer, body: T::Hash[String, T.untyped]).returns(RackResponse) }
        def json(status, body)
          [status, { "content-type" => "application/json" }, [JSON.generate(body)]]
        end
      end
    end
  end
end
