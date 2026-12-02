# typed: false
# frozen_string_literal: true

require "fileutils"
require "fleet/testing/fake_sts"
require_relative "fake_slack_server"

module E2E
  # The processes reach Bedrock the way they do on EKS with IRSA: a role ARN and a web
  # identity token file, no static keys, with STS pointed at the fake STS
  # (Fleet::Testing::FakeSts, served from the spec process). The brain assumes the role,
  # signs Converse with SigV4 using the assumed credentials, and the fake LLM records which
  # access key signed each request (it does not check the signature).
  module IRSA
    ROLE_ARN = "arn:aws:iam::111122223333:role/fleet-brain-e2e"
    TOKEN = "e2e-projected-service-account-token"
    # Short, so every Bedrock run in the suite refreshes (at half-life, 3 s) and
    # spec/e2e/irsa_spec.rb can wait out one set of credentials mid-run.
    DURATION_MS = 6_000

    def self.token_file(stack) = File.join(stack.work_dir, "irsa", "token")

    # Static keys, profiles and container credentials are unset so a developer's own AWS
    # environment cannot win the credential chain over web identity.
    def self.env(stack)
      { "AWS_ACCESS_KEY_ID" => nil, "AWS_SECRET_ACCESS_KEY" => nil, "AWS_SESSION_TOKEN" => nil,
        "AWS_PROFILE" => nil, "AWS_CONTAINER_CREDENTIALS_FULL_URI" => nil,
        "AWS_CONTAINER_CREDENTIALS_RELATIVE_URI" => nil, "AWS_REGION" => "us-east-1",
        "AWS_ROLE_ARN" => ROLE_ARN, "AWS_WEB_IDENTITY_TOKEN_FILE" => token_file(stack),
        "AWS_ENDPOINT_URL_STS" => stack.fake_sts_url }
    end

    # Writes the stand-in for the projected service account token and starts the fake STS
    # that accepts it. Returns the server, for Stack#down!.
    def self.start(stack)
      path = token_file(stack)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, TOKEN)
      # Dev Vault's AWS engine assumes roles here too (spec/e2e/aws_tools_spec.rb), from its
      # container, so it binds where host.containers.internal reaches the host.
      FakeSlackServer.start(port: stack.fake_sts_port, log_path: File.join(stack.log_dir, "fake-sts.log"),
                            app: sts, name: "the fake STS", host: ToolServices.kube_host)
    end

    # The fake STS app: the credentials it issued open the fake AWS (ToolServices::FakeAws).
    def self.sts = @sts ||= Fleet::Testing::FakeSts::App.new(token: TOKEN, duration_ms: DURATION_MS)
  end
end
