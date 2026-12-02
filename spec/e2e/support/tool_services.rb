# typed: false
# frozen_string_literal: true

require "base64"
require "json"
require "net/http"
require "rack"
require "securerandom"
require "stringio"
require_relative "fake_slack_server"
require_relative "../../support/fake_kubernetes"
require_relative "fake_pagerduty"

module E2E
  # The upstreams of the platform tool services (ADR-0011) in the stack, served from the spec
  # process like the other fakes:
  #
  # - FakeLoki answers the Loki HTTP API the `loki` mount calls (LOKI_URL points the Rails
  #   server at it) and records every request with its Authorization and X-Scope-OrgID, so a
  #   spec sees which credential the mount presented for a run. It also lists label names and
  #   streams (`labels`, `series`).
  # - FakePrometheus (fake_prometheus.rb) answers the Prometheus HTTP API v1 the `prometheus`
  #   mount calls (PROMETHEUS_URL), recording requests the same way.
  # - FakeKubernetes answers the one call dev Vault's kubernetes secrets engine makes for a
  #   role bound to an existing service account: a TokenRequest
  #   (POST /api/v1/namespaces/<ns>/serviceaccounts/<sa>/token). Vault runs in a container,
  #   so it binds where host.containers.internal reaches the host.
  module ToolServices
    def self.loki_port = @loki_port ||= Integer(ENV["FLEET_E2E_FAKE_LOKI_PORT"] || E2E.free_port)
    def self.loki_url = "http://127.0.0.1:#{loki_port}"
    def self.kube_port = @kube_port ||= Integer(ENV["FLEET_E2E_FAKE_KUBE_PORT"] || E2E.free_port)
    def self.kube_host = RUBY_PLATFORM.include?("linux") ? "0.0.0.0" : "127.0.0.1"
    # Where dev Vault, in its container, reaches the fake Kubernetes API.
    def self.kube_url_for_vault = "http://host.containers.internal:#{kube_port}"
    def self.notion_port = @notion_port ||= Integer(ENV["FLEET_E2E_FAKE_NOTION_PORT"] || E2E.free_port)
    def self.notion_url = "http://127.0.0.1:#{notion_port}"
    def self.pagerduty_port = @pagerduty_port ||= Integer(ENV["FLEET_E2E_FAKE_PAGERDUTY_PORT"] || E2E.free_port)
    def self.pagerduty_url = "http://127.0.0.1:#{pagerduty_port}"
    # The pagerduty mount's output cap, low enough for spec/e2e/pagerduty_tools_spec.rb to hit.
    PAGERDUTY_MAX_BYTES = 4096
    def self.prometheus_port = @prometheus_port ||= Integer(ENV["FLEET_E2E_FAKE_PROMETHEUS_PORT"] || E2E.free_port)
    def self.prometheus_url = "http://127.0.0.1:#{prometheus_port}"

    # The tool service mounts are this stack's Rails server's (FLEET_PLATFORM_MCP_URL for control
    # and its sandboxes). The notion mount is built only when its databases are configured; it
    # files write-ups at the fake Notion API.
    def self.env(gateway_url)
      { "FLEET_PLATFORM_MCP_URL" => "#{gateway_url}/mcp", "LOKI_URL" => loki_url, "LOKI_TENANT" => "e2e-default",
        "NOTION_DATABASES" => JSON.generate("investigation" => "e2e-investigations"),
        "NOTION_API_URL" => "#{notion_url}/v1",
        "PAGERDUTY_API_URL" => pagerduty_url, "PAGERDUTY_MAX_BYTES" => PAGERDUTY_MAX_BYTES.to_s,
        "PROMETHEUS_URL" => prometheus_url, "PROMETHEUS_TENANT" => "e2e-default",
        "FLEET_K8S_CLUSTERS" => JSON.generate("default" => { "server" => "http://127.0.0.1:#{kube_port}" }),
        # The postgres mount reaches source-db on its published port (spec/e2e/postgres_tools_spec.rb).
        "FLEET_PG_HOSTS" => "127.0.0.1",
        **aws_env }
    end

    def self.loki = @loki ||= FakeLoki.new
    def self.kube = @kube ||= FakeKubernetes.new
    def self.notion = @notion ||= FakeNotion.new
    def self.pagerduty = @pagerduty ||= FakePagerduty.new
    def self.prometheus = @prometheus ||= FakePrometheus.new

    # The aws mount (FakeAws, fake_aws.rb): us-east-1 only; every service at the fake AWS but
    # STS, which is the stack's fake STS (the one dev Vault's AWS engine assumes roles at).
    # With the AWS emulator (aws_emulator.rb), both at the router in front of the fakes and it.
    def self.aws_port = @aws_port ||= Integer(ENV["FLEET_E2E_FAKE_AWS_PORT"] || E2E.free_port)
    def self.aws_url = "http://127.0.0.1:#{aws_port}"
    def self.aws = @aws ||= FakeAws.new(IRSA.sts)

    def self.aws_env
      { "FLEET_AWS_REGIONS" => "us-east-1",
        "FLEET_AWS_ENDPOINTS" => JSON.generate(AwsEmulator.endpoints(Stack.instance) ||
                                               { "default" => aws_url, "sts" => Stack.instance.fake_sts_url }) }
    end

    def self.start(stack) # rubocop:disable Metrics/AbcSize -- a flat list of fakes
      [FakeSlackServer.start(port: loki_port, log_path: File.join(stack.log_dir, "fake-loki.log"), app: loki,
                             name: "the fake Loki"),
       FakeSlackServer.start(port: kube_port, log_path: File.join(stack.log_dir, "fake-kube.log"), app: kube,
                             name: "the fake Kubernetes API", host: kube_host),
       FakeSlackServer.start(port: notion_port, log_path: File.join(stack.log_dir, "fake-notion.log"), app: notion,
                             name: "the fake Notion API"),
       FakeSlackServer.start(port: pagerduty_port, log_path: File.join(stack.log_dir, "fake-pagerduty.log"),
                             app: pagerduty, name: "the fake PagerDuty API"),
       FakeSlackServer.start(port: prometheus_port, log_path: File.join(stack.log_dir, "fake-prometheus.log"),
                             app: prometheus, name: "the fake Prometheus API"),
       FakeSlackServer.start(port: aws_port, log_path: File.join(stack.log_dir, "fake-aws.log"), app: aws,
                             name: "the fake AWS APIs"),
       AwsEmulator.start(stack)].compact
    end

    # Records requests; a subclass answers them.
    class Recorder
      Request = Struct.new(:verb, :path, :query, :authorization, :tenant, :body, keyword_init: true)

      def initialize
        @mutex = Mutex.new
        @requests = []
      end

      def requests = @mutex.synchronize { @requests.dup }

      def call(env)
        request = Rack::Request.new(env)
        body = request.body&.read.to_s
        @mutex.synchronize do
          @requests << Request.new(verb: request.request_method, path: request.path_info,
                                   query: Rack::Utils.parse_query(request.query_string),
                                   authorization: env["HTTP_AUTHORIZATION"], tenant: env["HTTP_X_SCOPE_ORGID"],
                                   body: body)
        end
        answer(request, body)
      end

      def json(status, body) = [status, { "content-type" => "application/json" }, [JSON.generate(body)]]
    end

    # Two streams for any query_range, label values for any label.
    class FakeLoki < Recorder
      LINE = "level=error msg=\"e2e loki line\""

      def answer(request, _body)
        case request.path_info
        when "/loki/api/v1/query_range"
          json(200, { "status" => "success",
                      "data" => { "resultType" => "streams",
                                  "result" => [{ "stream" => { "app" => "e2e" },
                                                 "values" => [["1762992000000000000", LINE]] }] } })
        when %r{\A/loki/api/v1/label/[^/]+/values\z} then json(200, { "status" => "success", "data" => ["e2e"] })
        when "/loki/api/v1/labels" then json(200, { "status" => "success", "data" => %w[app e2e_label namespace] })
        when "/loki/api/v1/series"
          json(200, { "status" => "success", "data" => [{ "app" => "e2e", "namespace" => "e2e", "pod" => "e2e-0" }] })
        else json(404, { "error" => "not found" })
        end
      end
    end

    # Creates a page for any POST /v1/pages (numbered from 1), and answers nothing else.
    class FakeNotion < Recorder
      def pages = requests.select { |r| r.verb == "POST" && r.path == "/v1/pages" }

      def answer(request, _body)
        return json(404, { "object" => "error" }) unless request.post? && request.path_info == "/v1/pages"

        number = pages.size
        json(200,
             { "object" => "page", "id" => "e2e-page-#{number}", "url" => "https://notion.test/e2e-page-#{number}" })
      end
    end

    # A TokenRequest for any service account: a fresh token per request, remembered.
    class FakeKubernetes < Recorder
      TOKEN_PATH = %r{\A/api/v1/namespaces/(?<namespace>[^/]+)/serviceaccounts/(?<account>[^/]+)/token\z}

      def issued = @mutex.synchronize { @issued ||= [] }.dup

      # The API objects the kubernetes tool service reads and changes (spec/support/fake_kubernetes.rb):
      # the payments scenario, fresh per `reset_api`.
      def api = @mutex.synchronize { @api ||= ::FakeKubernetes.new }
      def reset_api = @mutex.synchronize { @api = ::FakeKubernetes.new }

      # The service account a bearer was issued for, or nil when Vault issued no such token.
      def account_of(authorization)
        token = authorization.to_s.delete_prefix("Bearer ")
        issued.find { |i| i["token"] == token }&.fetch("account")
      end

      def answer(request, body)
        match = TOKEN_PATH.match(request.path_info)
        return api_answer(request, body) unless match

        token = jwt(match[:namespace], match[:account])
        @mutex.synchronize do
          (@issued ||= []) << { "namespace" => match[:namespace], "account" => match[:account], "token" => token }
        end
        # client-go sends the TokenRequest as protobuf (body starts "k8s\0") and accepts JSON back.
        json(201, { "kind" => "TokenRequest", "apiVersion" => "authentication.k8s.io/v1",
                    "metadata" => { "name" => match[:account], "namespace" => match[:namespace] },
                    "spec" => { "audiences" => [], "expirationSeconds" => 600, "_bytes" => body.bytesize },
                    "status" => { "token" => token,
                                  "expirationTimestamp" => (Time.now.utc + 600).strftime("%Y-%m-%dT%H:%M:%SZ") } })
      end

      # Any other call is the tool service's: only a token Vault had issued opens the API.
      def api_answer(request, body)
        if account_of(request.env["HTTP_AUTHORIZATION"]).nil?
          return json(401, { "kind" => "Status", "status" => "Failure", "code" => 401, "reason" => "Unauthorized",
                             "message" => "the bearer is not a token this cluster issued" })
        end

        api.call(request.env.merge("rack.input" => StringIO.new(body)))
      end

      # Vault reads the token's lifetime from its claims without checking the signature, so a
      # JWT-shaped token with a fake signature is enough.
      def jwt(namespace, account)
        now = Time.now.to_i
        part = ->(value) { Base64.urlsafe_encode64(JSON.generate(value), padding: false) }
        claims = { "iss" => "kubernetes/serviceaccount", "sub" => "system:serviceaccount:#{namespace}:#{account}",
                   "aud" => ["e2e"], "iat" => now, "nbf" => now, "exp" => now + 600, "jti" => SecureRandom.hex(8) }
        "#{part.call({ 'alg' => 'RS256', 'typ' => 'JWT' })}.#{part.call(claims)}." \
          "#{Base64.urlsafe_encode64(SecureRandom.bytes(32), padding: false)}"
      end
    end
  end
end

require_relative "fake_prometheus"
require_relative "fake_aws"
