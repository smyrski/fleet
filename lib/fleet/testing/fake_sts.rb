# typed: strict
# frozen_string_literal: true

require "json"
require "securerandom"
require "time"
require "uri"
require "sorbet-runtime"

module Fleet
  module Testing
    # A Rack stand-in for AWS STS in end-to-end tests (docs/e2e.md): the calls IRSA, Vault's
    # AWS secrets engine and the aws tool service make. Point AWS_ENDPOINT_URL_STS (or Vault's
    # sts_endpoint) at it. Signatures are not checked.
    #
    #   POST /   Action=AssumeRoleWithWebIdentity (query protocol, form-encoded), answered
    #            with STS's XML. The token must equal `token` when one is set (else
    #            InvalidIdentityToken), and RoleArn must look like an IAM role ARN (else
    #            ValidationError). Each call issues new credentials: access key id
    #            `ASIAFAKE` + a 12-digit sequence number, expiring `duration_ms` from now.
    #            Action=AssumeRole (what Vault's AWS engine calls for an assumed_role role)
    #            the same, without a token, expiring after DurationSeconds when given.
    #            Action=GetCallerIdentity answers for the access key that signed the request
    #            (its Authorization header's Credential), which must be one this fake issued.
    #
    # Control endpoints, used by specs:
    #   GET  /_fake/calls     every STS call, oldest first (secrets left out)
    #   PUT  /_fake/config    {"duration_ms": N} for credentials issued from now on
    #   POST /_fake/reset     forget calls
    #   GET  /_fake/health
    module FakeSts
      class App
        extend T::Sig

        Env = T.type_alias { T::Hash[String, T.untyped] }
        RackResponse = T.type_alias { [Integer, T::Hash[String, String], T::Array[String]] }
        Call = T.type_alias { T::Hash[String, T.untyped] }
        Clock = T.type_alias { T.proc.returns(Integer) }

        NAMESPACE = "https://sts.amazonaws.com/doc/2011-06-15/"
        ROLE_ARN = %r{\Aarn:aws[\w-]*:iam::(\d{12}):role/([\w+=,.@/-]+)\z}
        DEFAULT_DURATION_MS = 3_600_000
        WALL_MS = T.let(-> { Integer(Process.clock_gettime(Process::CLOCK_REALTIME, :millisecond)) }, Clock)

        sig { params(token: T.nilable(String), duration_ms: Integer, clock: Clock).void }
        def initialize(token: nil, duration_ms: DEFAULT_DURATION_MS, clock: WALL_MS)
          @token = token
          @duration_ms = duration_ms
          @clock = clock
          @mutex = T.let(Mutex.new, Mutex)
          @calls = T.let([], T::Array[Call])
          @issued = T.let(0, Integer)
          @roles = T.let({}, T::Hash[String, [String, String]])
          @users = T.let({}, T::Hash[String, String])
        end

        # A copy of every call: {"seq", "action", "role_arn", "role_session_name", "status",
        # "error", "access_key_id", "issued_at_ms", "expires_at_ms"}.
        sig { returns(T::Array[Call]) }
        def calls
          @mutex.synchronize { JSON.parse(JSON.generate(@calls)) }
        end

        # The role ARN credentials with this access key id were issued for, or nil.
        sig { params(access_key_id: String).returns(T.nilable(String)) }
        def role_of(access_key_id)
          @mutex.synchronize { @roles[access_key_id]&.first }
        end

        # Long-term keys GetCallerIdentity answers for as the IAM user `arn` (Vault's AWS engine
        # checks its root keys this way before it assumes a role).
        sig { params(access_key_id: String, arn: String).void }
        def add_user(access_key_id, arn)
          @mutex.synchronize { @users[access_key_id] = arn }
        end

        sig { params(env: Env).returns(RackResponse) }
        def call(env)
          method = env["REQUEST_METHOD"].to_s
          path = env["PATH_INFO"].to_s
          return control(method, path, env) if path.start_with?("/_fake/")
          return error(404, "Sender", "UnknownOperation", "fake-sts: no route for #{method} #{path}") unless
            method == "POST" && ["", "/"].include?(path)

          params = URI.decode_www_form(read_body(env)).to_h
          return caller_identity(env) if params["Action"] == "GetCallerIdentity"

          sts(params)
        end

        private

        sig { params(method: String, path: String, env: Env).returns(RackResponse) }
        def control(method, path, env)
          case [method, path]
          when ["GET", "/_fake/calls"] then json(200, { "calls" => calls })
          when ["PUT", "/_fake/config"] then configure(env)
          when ["POST", "/_fake/reset"]
            @mutex.synchronize { @calls = [] }
            json(200, { "reset" => true })
          when ["GET", "/_fake/health"] then json(200, { "ok" => true, "calls" => @calls.size })
          else json(404, { "error" => "fake-sts: no route for #{method} #{path}" })
          end
        end

        sig { params(env: Env).returns(RackResponse) }
        def configure(env)
          duration = JSON.parse(read_body(env))["duration_ms"]
          return json(422, { "error" => "duration_ms must be a positive integer" }) unless
            duration.is_a?(Integer) && duration.positive?

          @mutex.synchronize { @duration_ms = duration }
          json(200, { "duration_ms" => duration })
        rescue JSON::ParserError, NoMethodError, TypeError
          json(422, { "error" => "body must be a JSON object with duration_ms" })
        end

        sig { params(params: T::Hash[String, String]).returns(RackResponse) }
        def sts(params)
          action = params["Action"].to_s
          call = { "action" => action, "role_arn" => params["RoleArn"],
                   "role_session_name" => params["RoleSessionName"] }
          problem = rejection(params)
          return reject(call, *problem) if problem

          issue(call, params)
        end

        # [status, code, message] when STS would refuse the call.
        sig { params(params: T::Hash[String, String]).returns(T.nilable([Integer, String, String])) }
        def rejection(params)
          action = params["Action"].to_s
          return [400, "InvalidAction", "Could not find operation #{action}"] unless
            %w[AssumeRoleWithWebIdentity AssumeRole].include?(action)
          return [400, "ValidationError", "RoleArn is not an IAM role ARN"] unless
            ROLE_ARN.match?(params["RoleArn"].to_s)
          return [400, "ValidationError", "RoleSessionName is required"] if params["RoleSessionName"].to_s.empty?
          return nil if action == "AssumeRole"

          token = params["WebIdentityToken"].to_s
          return nil unless token.empty? || (@token && token != @token)

          [400, "InvalidIdentityToken", "The web identity token is not valid"]
        end

        sig { params(call: Call, status: Integer, code: String, message: String).returns(RackResponse) }
        def reject(call, status, code, message)
          log(call.merge("status" => status, "error" => code))
          error(status, "Sender", code, message)
        end

        sig { params(call: Call, params: T::Hash[String, String]).returns(RackResponse) }
        def issue(call, params)
          now = @clock.call
          seconds = params["DurationSeconds"].to_s
          key, expires = @mutex.synchronize do
            @issued += 1
            issued = format("ASIAFAKE%012d", @issued)
            @roles[issued] = [params.fetch("RoleArn"), params.fetch("RoleSessionName")]
            [issued, now + (seconds.empty? ? @duration_ms : Integer(seconds, 10) * 1000)]
          end
          log(call.merge("status" => 200, "access_key_id" => key, "issued_at_ms" => now, "expires_at_ms" => expires))
          xml(200, success(params, key, expires))
        end

        sig { params(params: T::Hash[String, String], key: String, expires_ms: Integer).returns(String) }
        def success(params, key, expires_ms)
          action = params.fetch("Action")
          session = params.fetch("RoleSessionName")
          expiration = Time.at(Rational(expires_ms, 1000)).utc.strftime("%Y-%m-%dT%H:%M:%S.%LZ")
          web = if action == "AssumeRoleWithWebIdentity"
                  "<SubjectFromWebIdentityToken>system:serviceaccount:fleet:fake</SubjectFromWebIdentityToken>" \
                    "<Audience>sts.amazonaws.com</Audience><Provider>oidc.eks.fake</Provider>"
                else
                  ""
                end
          <<~XML
            <#{action}Response xmlns="#{NAMESPACE}">
              <#{action}Result>
                #{web}
                <AssumedRoleUser>
                  <Arn>#{escape(assumed_arn(params.fetch('RoleArn'), session))}</Arn>
                  <AssumedRoleId>AROAFAKE:#{escape(session)}</AssumedRoleId>
                </AssumedRoleUser>
                <Credentials>
                  <AccessKeyId>#{key}</AccessKeyId>
                  <SecretAccessKey>#{SecureRandom.hex(20)}</SecretAccessKey>
                  <SessionToken>fake-session-#{key}-#{SecureRandom.hex(16)}</SessionToken>
                  <Expiration>#{expiration}</Expiration>
                </Credentials>
              </#{action}Result>
              <ResponseMetadata><RequestId>#{SecureRandom.uuid}</RequestId></ResponseMetadata>
            </#{action}Response>
          XML
        end

        # The assumed-role ARN STS gives a session of `role_arn`.
        sig { params(role_arn: String, session: String).returns(String) }
        def assumed_arn(role_arn, session)
          match = T.must(ROLE_ARN.match(role_arn))
          "arn:aws:sts::#{match[1]}:assumed-role/#{match[2]}/#{session}"
        end

        # GetCallerIdentity for the access key in the request's SigV4 Authorization header.
        sig { params(env: Env).returns(RackResponse) }
        def caller_identity(env)
          key = env["HTTP_AUTHORIZATION"].to_s[%r{Credential=([^/,\s]+)/}, 1].to_s
          role, session = @mutex.synchronize { @roles[key] }
          user = @mutex.synchronize { @users[key] }
          call = { "action" => "GetCallerIdentity", "access_key_id" => key, "role_arn" => role }
          arn, user_id = if role && session
                           [assumed_arn(role, session), "AROAFAKE:#{session}"]
                         elsif user
                           [user, "AIDAFAKE#{key}"]
                         end
          return reject(call, 403, "InvalidClientTokenId", "The security token included in the request is invalid") if
            arn.nil?

          log(call.merge("status" => 200))
          xml(200, <<~XML)
            <GetCallerIdentityResponse xmlns="#{NAMESPACE}">
              <GetCallerIdentityResult>
                <Arn>#{escape(arn)}</Arn>
                <UserId>#{escape(user_id.to_s)}</UserId>
                <Account>#{arn.split(':')[4]}</Account>
              </GetCallerIdentityResult>
              <ResponseMetadata><RequestId>#{SecureRandom.uuid}</RequestId></ResponseMetadata>
            </GetCallerIdentityResponse>
          XML
        end

        sig { params(status: Integer, type: String, code: String, message: String).returns(RackResponse) }
        def error(status, type, code, message)
          xml(status, <<~XML)
            <ErrorResponse xmlns="#{NAMESPACE}">
              <Error><Type>#{type}</Type><Code>#{code}</Code><Message>#{escape(message)}</Message></Error>
              <RequestId>#{SecureRandom.uuid}</RequestId>
            </ErrorResponse>
          XML
        end

        sig { params(call: Call).void }
        def log(call)
          @mutex.synchronize { @calls << { "seq" => @calls.size + 1 }.merge(call) }
        end

        sig { params(text: String).returns(String) }
        def escape(text)
          text.gsub("&", "&amp;").gsub("<", "&lt;").gsub(">", "&gt;").gsub('"', "&quot;")
        end

        sig { params(env: Env).returns(String) }
        def read_body(env)
          input = env["rack.input"]
          input.nil? ? "" : input.read.to_s
        end

        sig { params(status: Integer, body: String).returns(RackResponse) }
        def xml(status, body)
          [status, { "content-type" => "text/xml" }, [body]]
        end

        sig { params(status: Integer, body: T::Hash[String, T.untyped]).returns(RackResponse) }
        def json(status, body)
          [status, { "content-type" => "application/json" }, [JSON.generate(body)]]
        end
      end
    end
  end
end
