# typed: false
# frozen_string_literal: true

require "net/http"
require "rack"

module E2E
  # Floci, a local AWS emulator, in the stack (FLEET_E2E_AWS_EMULATOR=1; compose profile
  # `aws-emulator`; docs/e2e.md): the pinned floci/floci 2.3.0 image, in memory, with EC2,
  # ECS and RDS in mock mode (no Docker socket; instances and tasks are records only). It
  # takes any SigV4 keys without checking signatures; a 12-digit access key id is the account
  # it acts in, and STS sessions it issued act in their role's account.
  #
  # The `aws` mount reaches it through Router, so the fake AWS (fake_aws.rb, for
  # spec/e2e/aws_tools_spec.rb) keeps serving the keys the fake STS issued while every other
  # key, such as the STS sessions dev Vault's AWS engine assumes at the emulator for
  # spec/e2e/aws_emulator_spec.rb, reaches Floci. Mixed into Stack; it reads Stack's @env
  # and @ports.
  module AwsEmulator
    SERVICE = "aws-emulator"
    PORT = 4566
    # The account the specs seed and lease in: the access key id Floci reads it from.
    ACCOUNT = "111122223333"

    def aws_emulator? = @env["FLEET_E2E_AWS_EMULATOR"] == "1"
    def aws_emulator_url = aws_emulator? ? "http://127.0.0.1:#{@ports.fetch(SERVICE)}" : nil
    # Where dev Vault, in its container on the same compose network, reaches the emulator.
    def aws_emulator_url_for_vault = "http://#{SERVICE}:#{PORT}"

    def self.router_port = @router_port ||= Integer(ENV["FLEET_E2E_AWS_ROUTER_PORT"] || E2E.free_port)
    def self.router_url = "http://127.0.0.1:#{router_port}"

    # The `aws` mount's endpoints: the router as the default for every service, STS included,
    # while the emulator runs; else nil (the fake AWS and fake STS directly).
    def self.endpoints(stack)
      stack.aws_emulator? ? { "default" => router_url } : nil
    end

    # The router's server, or nil without the emulator.
    def self.start(stack)
      return nil unless stack.aws_emulator?

      router = Router.new(fake_aws: ToolServices.aws, fake_sts: IRSA.sts, emulator: -> { stack.aws_emulator_url })
      FakeSlackServer.start(port: router_port, log_path: File.join(stack.log_dir, "aws-router.log"), app: router,
                            name: "the AWS router")
    end

    private

    def wait_for_aws_emulator
      E2E.wait_until(timeout_ms: Stack::BOOT_TIMEOUT_MS, message: "the AWS emulator at #{aws_emulator_url}") do
        Net::HTTP.get_response(URI("#{aws_emulator_url}/_floci/health")).is_a?(Net::HTTPSuccess)
      rescue StandardError
        false
      end
    end

    # Sends a request signed with a key the fake STS issued to the fake STS (STS calls) or
    # the fake AWS, and any other request to the emulator unchanged (Floci checks no
    # signatures, so the new Host does not matter).
    class Router
      SCOPE = %r{Credential=(?<key>[^/]+)/\d{8}/[^/]+/(?<service>[^/]+)/aws4_request}
      HOP = %w[connection transfer-encoding keep-alive content-length].freeze

      def initialize(fake_aws:, fake_sts:, emulator:)
        @fake_aws = fake_aws
        @fake_sts = fake_sts
        @emulator = emulator
      end

      def call(env)
        scope = SCOPE.match(env["HTTP_AUTHORIZATION"].to_s)
        return forward(env) if scope.nil? || @fake_sts.role_of(scope[:key]).nil?

        scope[:service] == "sts" ? @fake_sts.call(env) : @fake_aws.call(env)
      end

      private

      def forward(env)
        request = Rack::Request.new(env)
        uri = URI("#{@emulator.call}#{request.fullpath}")
        upstream = Net::HTTPGenericRequest.new(request.request_method, request.body ? true : false, true, uri,
                                               headers(env))
        upstream.body = request.body&.read.to_s
        response = Net::HTTP.start(uri.host, uri.port, read_timeout: 30) { |http| http.request(upstream) }
        out = response.to_hash.except(*HOP).transform_values { |v| v.join(", ") }
        [Integer(response.code), out, [response.body.to_s]]
      end

      def headers(env)
        out = env.select { |k, _| k.start_with?("HTTP_") && k != "HTTP_HOST" }
                 .to_h { |k, v| [k.delete_prefix("HTTP_").downcase.tr("_", "-"), v] }
        out["content-type"] = env["CONTENT_TYPE"] if env["CONTENT_TYPE"]
        out
      end
    end
  end
end
