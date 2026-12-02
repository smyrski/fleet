# typed: false
# frozen_string_literal: true

require "json"

module E2E
  module ToolServices
    # The Prometheus HTTP API v1 the `prometheus` mount calls (PROMETHEUS_URL), answering with
    # the shapes a real Prometheus returns for a payments namespace and recording every
    # request with its Authorization and X-Scope-OrgID (Recorder):
    #
    #   /api/v1/query         a 3-series vector; e2e_big_metric 3000 series with long labels;
    #                         a query with unbalanced parentheses a 400 bad_data parse error
    #   /api/v1/query_range   2 series on the requested start/end/step grid
    #   /api/v1/alerts        a firing payments alert, a firing infra alert, a pending one
    #   /api/v1/rules         one group with an alerting and a recording rule
    #   /api/v1/targets       three active targets, one down
    #   /api/v1/series, /api/v1/labels, /api/v1/label/<name>/values
    class FakePrometheus < Recorder
      PODS = %w[checkout-7d9f8c6b5-p9r2m checkout-7d9f8c6b5-x2k4q checkout-7d9f8c6b5-z8w1n].freeze
      NOW = 1_794_571_200

      def answer(request, _body)
        params = request.params
        case request.path_info
        when "/api/v1/query" then query(params["query"].to_s)
        when "/api/v1/query_range" then range(params)
        when "/api/v1/alerts" then ok({ "alerts" => ALERTS })
        when "/api/v1/rules" then ok({ "groups" => RULES })
        when "/api/v1/targets" then ok({ "activeTargets" => TARGETS, "droppedTargets" => [] })
        when "/api/v1/series" then ok(PODS.map do |pod|
          { "__name__" => "up", "namespace" => "payments", "pod" => pod }
        end)
        when "/api/v1/labels" then ok(%w[__name__ container namespace pod])
        when %r{\A/api/v1/label/[^/]+/values\z} then ok(%w[http_requests_total kube_pod_container_status_restarts_total
                                                           up])
        else json(404, { "status" => "error", "errorType" => "not_found", "error" => "not found" })
        end
      end

      def ok(data) = json(200, { "status" => "success", "data" => data })

      def query(promql)
        if promql.count("(") != promql.count(")")
          return json(400, { "status" => "error", "errorType" => "bad_data",
                             "error" => "1:#{promql.size + 1}: parse error: unclosed left parenthesis" })
        end
        count = promql.include?("e2e_big_metric") ? 3000 : PODS.size
        result = Array.new(count) do |i|
          pod = PODS[i % PODS.size]
          metric = { "namespace" => "payments", "pod" => pod }
          metric["replica_set_template_hash"] = "#{'x' * 40}-#{i}" if count > PODS.size
          { "metric" => metric, "value" => [NOW, format("0.%04d", i + 12)] }
        end
        ok({ "resultType" => "vector", "result" => result })
      end

      def range(params)
        start = Integer(params["start"])
        stop = Integer(params["end"])
        step = Integer(params["step"])
        series = PODS.first(2).map do |pod|
          values = (start..stop).step(step).each_with_index.map { |ts, i| [ts, (i % 4).to_s] }
          { "metric" => { "namespace" => "payments", "pod" => pod }, "values" => values }
        end
        ok({ "resultType" => "matrix", "result" => series })
      end

      ALERTS = [
        { "labels" => { "alertname" => "KubePodCrashLooping", "severity" => "critical", "namespace" => "payments",
                        "pod" => PODS[0] },
          "annotations" => { "summary" => "Pod payments/#{PODS[0]} is crash looping" },
          "state" => "firing", "activeAt" => "2026-11-13T11:52:03.1Z", "value" => "5e+00" },
        { "labels" => { "alertname" => "NodeDiskPressure", "severity" => "warning", "namespace" => "infra" },
          "state" => "firing", "activeAt" => "2026-11-13T10:00:00Z", "value" => "1e+00" },
        { "labels" => { "alertname" => "CheckoutLatencyHigh", "severity" => "warning", "namespace" => "payments" },
          "state" => "pending", "activeAt" => "2026-11-13T11:58:00Z", "value" => "1.2e+00" }
      ].freeze

      RULES = [
        { "name" => "payments.rules", "file" => "/etc/prometheus/rules/payments.yaml", "interval" => 30,
          "rules" => [
            { "type" => "alerting", "name" => "KubePodCrashLooping", "duration" => 300, "health" => "ok",
              "query" => 'increase(kube_pod_container_status_restarts_total{namespace="payments"}[10m]) > 3',
              "labels" => { "severity" => "critical" }, "state" => "firing",
              "alerts" => [{ "labels" => { "namespace" => "payments" } }] },
            { "type" => "recording", "name" => "namespace:http_requests:rate5m", "health" => "ok",
              "query" => 'sum by (namespace) (rate(http_requests_total{namespace="payments"}[5m]))' }
          ] }
      ].freeze

      TARGETS = [
        { "scrapePool" => "kubernetes-pods", "scrapeUrl" => "http://10.0.0.11:8080/metrics", "health" => "up",
          "labels" => { "job" => "kubernetes-pods", "namespace" => "payments", "pod" => PODS[1] },
          "lastScrape" => "2026-11-13T11:59:55Z", "lastError" => "" },
        { "scrapePool" => "kubernetes-pods", "scrapeUrl" => "http://10.0.0.12:8080/metrics", "health" => "down",
          "labels" => { "job" => "kubernetes-pods", "namespace" => "payments", "pod" => PODS[0] },
          "lastScrape" => "2026-11-13T11:59:50Z",
          "lastError" => "Get \"http://10.0.0.12:8080/metrics\": connection refused" },
        { "scrapePool" => "node", "scrapeUrl" => "http://10.0.1.1:9100/metrics", "health" => "down",
          "labels" => { "job" => "node", "namespace" => "infra" }, "lastScrape" => "2026-11-13T11:59:50Z",
          "lastError" => "context deadline exceeded" }
      ].freeze
    end
  end
end
