# typed: false
# frozen_string_literal: true

require "json"
require "net/http"
require "openssl"
require "uri"
require "yaml"

module E2E
  # A small JSON-over-HTTP client; every call returns a Reply with the parsed body.
  class HttpClient
    Reply = Struct.new(:status, :body, :raw, :headers) do
      def ok? = status.between?(200, 299)
    end

    def initialize(base_url)
      @uri = URI(base_url)
    end

    def get(path, headers: {})
      request(Net::HTTP::Get.new(path, headers))
    end

    def post(path, body = nil, headers: {})
      req = Net::HTTP::Post.new(path, { "Content-Type" => "application/json" }.merge(headers))
      req.body = body.is_a?(String) ? body : JSON.generate(body || {})
      request(req)
    end

    # A raw body with its own content type (Slack sends forms and signs the exact bytes).
    def post_raw(path, body, content_type:, headers: {})
      req = Net::HTTP::Post.new(path, { "Content-Type" => content_type }.merge(headers))
      req.body = body
      request(req)
    end

    def put(path, body, headers: {})
      req = Net::HTTP::Put.new(path, { "Content-Type" => "application/json" }.merge(headers))
      req.body = JSON.generate(body)
      request(req)
    end

    private

    def request(req)
      res = Net::HTTP.start(@uri.host, @uri.port, read_timeout: 60) { |http| http.request(req) }
      body = begin
        JSON.parse(res.body.to_s)
      rescue JSON::ParserError
        nil
      end
      Reply.new(res.code.to_i, body, res.body.to_s, res.each_header.to_h)
    end
  end

  # Drives the fake LLM's control endpoints (lib/fleet/testing/fake_llm/app.rb).
  class FakeLLMClient
    FIXTURES = File.expand_path("../fixtures/llm", __dir__)

    def initialize(base_url)
      @http = HttpClient.new(base_url)
    end

    # Loads a script: a Hash in the fixture format, or a fixture name / path (YAML or JSON).
    # `fixture("triage")` reads spec/e2e/fixtures/llm/triage.yaml. Clears the request log.
    def load(script)
      body = script.is_a?(Hash) ? script : YAML.safe_load_file(fixture_path(script))
      reply = @http.put("/_fake/script", body)
      raise Error, "fake LLM rejected the script: #{reply.raw}" unless reply.ok?

      reply.body
    end

    def reset
      @http.post("/_fake/reset")
    end

    # Every provider request received since the last load/reset, oldest first. Each entry has
    # "seq", "api" (anthropic | openai), "path", "headers", "body" (the parsed request JSON),
    # "response_index" (nil when nothing matched), "hold", and "status".
    def requests
      @http.get("/_fake/requests").body.fetch("requests")
    end

    def open_gate(name)
      @http.post("/_fake/gates/#{name}")
    end

    def wait_for_requests(count, timeout_ms: 60_000)
      E2E.wait_until(timeout_ms: timeout_ms, message: "#{count} request(s) at the fake LLM") do
        list = requests
        list if list.size >= count
      end
    end

    private

    def fixture_path(name)
      return name if File.file?(name)

      %w[.yaml .yml .json].map { |ext| File.join(FIXTURES, "#{name}#{ext}") }.find { |p| File.file?(p) } ||
        raise(Error, "no fixture #{name.inspect} in #{FIXTURES}")
    end
  end

  # The real gateway over HTTP, authenticated with the harness's webhook secrets.
  class GatewayClient
    def initialize(base_url)
      @http = HttpClient.new(base_url)
    end

    def alertmanager(team, agent, payload)
      @http.post("/webhooks/alertmanager/#{team}/#{agent}", payload, headers: bearer("alertmanager"))
    end

    def grafana(team, agent, payload)
      @http.post("/webhooks/grafana/#{team}/#{agent}", payload, headers: bearer("grafana"))
    end

    # POST a PagerDuty v3 webhook delivery, signed the way PagerDuty signs it
    # (X-PagerDuty-Signature: v1=<hex HMAC-SHA256 of the body>). `secret` defaults to the
    # agent's own subscription secret, else the shared `pagerduty` one.
    def pagerduty(team, agent, payload, secret: nil)
      secret ||= Stack::WEBHOOK_SECRETS["pagerduty:#{team}/#{agent}"] || Stack::WEBHOOK_SECRETS.fetch("pagerduty")
      body = JSON.generate(payload)
      signature = "v1=#{OpenSSL::HMAC.hexdigest('SHA256', secret, body)}"
      @http.post("/webhooks/pagerduty/#{team}/#{agent}", body, headers: { "X-PagerDuty-Signature" => signature })
    end

    # POST /api/runs: {team, agent, input, dedupe_key?, caller?}
    def start_run(team, agent, input = {}, **extra)
      body = { "team" => team, "agent" => agent, "input" => input }.merge(extra.transform_keys(&:to_s))
      @http.post("/api/runs", body, headers: bearer("api"))
    end

    def run(run_id)
      @http.get("/runs/#{run_id}", headers: bearer("api"))
    end

    def signal(run_id, name, payload = {})
      @http.post("/runs/#{run_id}/signals/#{name}", payload, headers: bearer("api"))
    end

    # ---- Slack (signed like Slack signs: v0 HMAC-SHA256 over "v0:<timestamp>:<body>")

    # POST /slack/events with an Events API envelope.
    def slack_event(envelope, secret: Stack::SLACK_SIGNING_SECRET)
      slack("/slack/events", JSON.generate(envelope), "application/json", secret)
    end

    # POST /slack/interactions with a Block Kit interaction (sent as the `payload` form field).
    def slack_interaction(payload, secret: Stack::SLACK_SIGNING_SECRET)
      body = URI.encode_www_form("payload" => JSON.generate(payload))
      slack("/slack/interactions", body, "application/x-www-form-urlencoded", secret)
    end

    def get(path, headers: {}) = @http.get(path, headers: headers)
    def post(path, body = nil, headers: {}) = @http.post(path, body, headers: headers)

    private

    def slack(path, body, content_type, secret)
      timestamp = Time.now.to_i.to_s
      signature = "v0=#{OpenSSL::HMAC.hexdigest('SHA256', secret, "v0:#{timestamp}:#{body}")}"
      headers = { "X-Slack-Request-Timestamp" => timestamp, "X-Slack-Signature" => signature }
      @http.post_raw(path, body, content_type: content_type, headers: headers)
    end

    def bearer(source)
      { "Authorization" => "Bearer #{Stack::WEBHOOK_SECRETS.fetch(source)}" }
    end
  end

  # Reads what the processes sent to the fake Slack Web API (lib/fleet/testing/fake_slack.rb).
  class FakeSlackClient
    def initialize(base_url)
      @http = HttpClient.new(base_url)
    end

    # Every Web API call, oldest first: {"seq", "method", "params", "authorized", "response"}. `method`
    # filters by Web API method (e.g. "chat.postMessage").
    def calls(method = nil)
      all = @http.get("/_fake/calls").body.fetch("calls")
      method ? all.select { |c| c["method"] == method } : all
    end

    def reset
      @http.post("/_fake/reset")
    end

    # Waits for a call of `method` whose params satisfy the block, and returns it.
    def wait_for(method, timeout_ms: 60_000, &matcher)
      E2E.wait_until(timeout_ms: timeout_ms, message: "a #{method} call at the fake Slack") do
        calls(method).find { |call| matcher.nil? || matcher.call(call["params"]) }
      end
    end
  end

  # Reads what the brain asked the fake STS (lib/fleet/testing/fake_sts.rb).
  class FakeStsClient
    def initialize(base_url)
      @http = HttpClient.new(base_url)
    end

    # Every AssumeRoleWithWebIdentity call since the stack started, oldest first:
    # {"seq", "action", "role_arn", "role_session_name", "status", "access_key_id",
    # "issued_at_ms", "expires_at_ms"} ("error" instead of the credentials on a rejection).
    def calls
      @http.get("/_fake/calls").body.fetch("calls")
    end

    # The issuing call for an access key id the fake handed out.
    def issued(access_key_id)
      calls.find { |c| c["access_key_id"] == access_key_id }
    end
  end
end
