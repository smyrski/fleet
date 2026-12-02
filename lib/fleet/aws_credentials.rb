# typed: strict
# frozen_string_literal: true

require "logger"
require "socket"
require "sorbet-runtime"
require "fleet/aws_credentials/fetcher"
require "fleet/aws_credentials/source"

module Fleet
  # AWS credentials for Fleet's own processes (design §10, "Platform identity"). Today that
  # is the brain, which signs Bedrock requests. Sandboxes never use this: they get AWS
  # access per run from Vault's AWS engine, and control strips these variables from them.
  #
  # The chain, first match wins, as in the AWS SDKs:
  #   1. Static keys: AWS_ACCESS_KEY_ID + AWS_SECRET_ACCESS_KEY (+ AWS_SESSION_TOKEN).
  #   2. Web identity, i.e. EKS IRSA: AWS_ROLE_ARN + AWS_WEB_IDENTITY_TOKEN_FILE, exchanged
  #      with STS AssumeRoleWithWebIdentity (AWS_ROLE_SESSION_NAME, AWS_ENDPOINT_URL_STS).
  #   3. Container credentials, i.e. EKS Pod Identity or ECS:
  #      AWS_CONTAINER_CREDENTIALS_FULL_URI or AWS_CONTAINER_CREDENTIALS_RELATIVE_URI.
  # Shared config files and the instance metadata service are deliberately left out: on a
  # node, IMDS would quietly hand the brain the node's role instead of failing.
  module AwsCredentials
    extend T::Sig

    DEFAULT_STS_REGION = "us-east-1"

    # The Source for the first configured link of the chain, or nil when none is. Building
    # it does no I/O; credentials are fetched on first use.
    sig do
      params(env: T::Hash[String, T.nilable(String)], session_name: String, clock: Clock, logger: Logger)
        .returns(T.nilable(Source))
    end
    def self.resolve(env, session_name:, clock: WALL_MS, logger: Logger.new(IO::NULL))
      fetcher = fetcher_for(env, session_name: session_name)
      return nil if fetcher.nil?

      Source.new(fetcher: fetcher, clock: clock, logger: logger)
    end

    sig { params(env: T::Hash[String, T.nilable(String)], session_name: String).returns(T.nilable(Fetcher)) }
    def self.fetcher_for(env, session_name:)
      static(env) || web_identity(env, session_name) || Container.from_env(env)
    end

    sig { params(env: T::Hash[String, T.nilable(String)]).returns(T.nilable(Static)) }
    def self.static(env)
      key = present(env, "AWS_ACCESS_KEY_ID")
      secret = present(env, "AWS_SECRET_ACCESS_KEY")
      return nil if key.nil? || secret.nil?

      Static.new(Snapshot.new(access_key_id: key, secret_access_key: secret,
                              session_token: present(env, "AWS_SESSION_TOKEN")))
    end

    sig { params(env: T::Hash[String, T.nilable(String)], session_name: String).returns(T.nilable(WebIdentity)) }
    def self.web_identity(env, session_name)
      role = present(env, "AWS_ROLE_ARN")
      token_file = present(env, "AWS_WEB_IDENTITY_TOKEN_FILE")
      return nil if role.nil? || token_file.nil?

      WebIdentity.new(role_arn: role, token_file: token_file,
                      session_name: present(env, "AWS_ROLE_SESSION_NAME") || session_name,
                      region: region(env) || DEFAULT_STS_REGION,
                      endpoint: present(env, "AWS_ENDPOINT_URL_STS") || present(env, "AWS_ENDPOINT_URL"))
    end

    sig { params(env: T::Hash[String, T.nilable(String)]).returns(T.nilable(String)) }
    def self.region(env)
      present(env, "AWS_REGION") || present(env, "AWS_DEFAULT_REGION")
    end

    # An STS role session name for this process: `<component>-<hostname>` (the pod name on
    # Kubernetes, which CloudTrail then shows), trimmed to STS's 64 allowed characters.
    sig { params(component: String, hostname: String).returns(String) }
    def self.session_name(component, hostname: Socket.gethostname)
      "#{component}-#{hostname}".gsub(/[^\w+=,.@-]/, "-")[0, 64].to_s
    end
  end
end

require "fleet/aws_credentials/web_identity"
require "fleet/aws_credentials/container"
