# typed: false
# frozen_string_literal: true

require "fleet/mcp/prometheus"

RSpec.describe Fleet::MCP::Prometheus::Shape do
  let(:t0) { 1_762_992_000 }

  describe ".labels and .time" do
    it "prints a series like PromQL and times as UTC, keeping fractions to the millisecond" do
      expect(described_class.labels({ "__name__" => "up", "job" => "api" })).to eq('up{job="api"}')
      expect(described_class.labels({ "job" => 'a"b' })).to eq('{job="a\"b"}')
      expect(described_class.labels(nil)).to eq("{}")
      expect(described_class.time(t0)).to eq("2025-11-13T00:00:00Z")
      expect(described_class.time(1_762_992_000.5)).to eq("2025-11-13T00:00:00.500Z")
      expect(described_class.time(nil)).to eq("")
      expect(described_class.stamp("2026-11-13T11:52:03.123456Z")).to eq("2026-11-13T11:52:03Z")
      expect(described_class.stamp("not a time")).to eq("not a time")
    end
  end

  describe ".instant" do
    it "renders vectors as value and series rows, values as Prometheus wrote them" do
      data = { "resultType" => "vector", "result" => [
        { "metric" => { "__name__" => "up", "job" => "api" }, "value" => [t0, "1"] },
        { "metric" => { "job" => "web" }, "value" => [t0, "0.25"] },
        { "metric" => { "job" => "h" }, "histogram" => [t0, { "count" => "4", "sum" => "1.5" }] },
        "junk"
      ] }
      expect(described_class.instant(data)).to eq(<<~TEXT.chomp)
        vector: 3 series at 2025-11-13T00:00:00Z
        1                           up{job="api"}
        0.25                        {job="web"}
        histogram(count=4,sum=1.5)  {job="h"}
      TEXT
      expect(described_class.instant({ "resultType" => "vector", "result" => [] })).to eq("vector: no series")
    end

    it "renders scalars, strings, range vectors and unknown results" do
      expect(described_class.instant({ "resultType" => "scalar", "result" => [t0, "+Inf"] }))
        .to eq("scalar at 2025-11-13T00:00:00Z: +Inf")
      expect(described_class.instant({ "resultType" => "string", "result" => [t0, "hi"] }))
        .to eq("string at 2025-11-13T00:00:00Z: hi")
      range = { "resultType" => "matrix", "result" => [{ "metric" => { "a" => "b" },
                                                         "values" => [[t0, "1"], [t0 + 15, "2"]],
                                                         "histograms" => [[t0 + 30, "junk"]] }] }
      expect(described_class.instant(range)).to eq(<<~TEXT.chomp)
        matrix: 1 series, samples as time=value
        [1] {a="b"}
            2025-11-13T00:00:00Z=1 2025-11-13T00:00:15Z=2 2025-11-13T00:00:30Z=histogram
      TEXT
      expect(described_class.instant({ "resultType" => "streams" })).to eq("no result")
      expect(described_class.instant(nil)).to eq("no result")
    end

    it "caps the series it lists" do
      many = Array.new(described_class::MAX_VECTOR_SERIES + 2) do |i|
        { "metric" => { "i" => i.to_s }, "value" => [t0, "1"] }
      end
      text = described_class.vector(many)
      expect(text.lines.size).to eq(described_class::MAX_VECTOR_SERIES + 2)
      expect(text.lines.last).to eq("... 2 more series not shown; aggregate (sum by, topk) or narrow the selector")
    end
  end

  describe ".matrix" do
    let(:grid) { described_class::Grid.new(start: t0, step: 60, points: 5) }

    it "prints each series' labels once, then its values on the step grid" do
      result = [{ "metric" => { "pod" => "a" }, "values" => [[t0, "1"], [t0 + 60, "2"], [t0 + 240, "NaN"],
                                                             [t0 - 60, "early"], [t0 + 300, "late"]] },
                { "metric" => { "pod" => "b" }, "values" => [[t0 + 120, "3"]] }]
      expect(described_class.matrix(result, grid)).to eq(<<~TEXT.chomp)
        matrix: 2 series, 5 points from 2025-11-13T00:00:00Z to 2025-11-13T00:04:00Z every 60s (point i is at start + i*60s; - is no sample)
        [1] {pod="a"}
            1 2 - - NaN
        [2] {pod="b"}
            - - 3 - -
      TEXT
      expect(described_class.matrix([], grid)).to eq("matrix: no series")
    end

    it "caps the series it prints" do
      many = Array.new(described_class::MAX_MATRIX_SERIES + 1) { |i| { "metric" => { "i" => i.to_s }, "values" => [] } }
      expect(described_class.matrix(many, grid).lines.last).to start_with("... 1 more series not shown")
    end
  end

  describe ".alerts" do
    it "lists firing before pending, oldest first, with labels, value and clipped annotations" do
      alerts = [
        { "labels" => { "alertname" => "Slow" }, "state" => "pending", "activeAt" => "2026-11-13T11:00:00Z",
          "value" => "1", "annotations" => "junk" },
        { "labels" => { "alertname" => "Crash", "severity" => "critical", "pod" => "a" }, "state" => "firing",
          "activeAt" => "2026-11-13T11:52:00Z", "value" => "5e+00",
          "annotations" => { "summary" => "Pod\n crash   looping", "description" => "x" * 400, "runbook" => "r" } },
        { "labels" => nil, "state" => "firing", "activeAt" => "2026-11-13T11:50:00Z", "value" => "2",
          "annotations" => { "summary" => " " } }
      ]
      expect(described_class.alerts(alerts)).to eq(<<~TEXT.chomp)
        alerts: 2 firing, 1 pending
        firing since 2026-11-13T11:50:00Z    {}  value=2
        firing since 2026-11-13T11:52:00Z  Crash  severity=critical  {pod="a"}  value=5e+00
          summary: Pod crash looping
          description: #{'x' * 300}...
        pending since 2026-11-13T11:00:00Z  Slow  {}  value=1
      TEXT
      expect(described_class.alerts([])).to eq("no alerts")
    end
  end

  describe ".rules" do
    it "lists groups with alerting and recording rules, and unhealthy rules' errors" do
      groups = [{ "name" => "payments", "file" => "/rules/p.yaml", "interval" => 30, "rules" => [
        { "type" => "alerting", "name" => "HighErrors", "query" => "sum(rate(x[5m]))\n  > 0.05", "duration" => 300,
          "labels" => { "severity" => "page" }, "alerts" => [{}], "state" => "firing", "health" => "ok" },
        { "type" => "alerting", "name" => "Quiet", "query" => "y", "duration" => 0, "labels" => {},
          "health" => "unknown" },
        { "type" => "recording", "name" => "job:x:rate5m", "query" => "rate(x[5m])", "health" => "err",
          "lastError" => "boom" }
      ] }]
      expect(described_class.rules(groups)).to eq(<<~TEXT.chomp)
        group payments (/rules/p.yaml, every 30s)
          alert HighErrors [firing, 1 active] for 300s {severity="page"}
            expr: sum(rate(x[5m])) > 0.05
          alert Quiet [inactive, 0 active]
            expr: y
          record job:x:rate5m
            expr: rate(x[5m])
            health err: boom
      TEXT
      expect(described_class.rules([])).to eq("no rules")
    end
  end

  describe ".targets" do
    let(:targets) do
      [{ "scrapePool" => "pods", "scrapeUrl" => "http://a/metrics", "labels" => { "pod" => "a" }, "health" => "up",
         "lastScrape" => "2026-11-13T12:00:00.5Z", "lastError" => "" },
       { "scrapePool" => "pods", "scrapeUrl" => "http://b/metrics", "labels" => { "pod" => "b" }, "health" => "down",
         "lastScrape" => "2026-11-13T12:00:01Z", "lastError" => "connection refused" },
       { "scrapePool" => "node", "scrapeUrl" => "http://n/metrics", "labels" => {}, "lastScrape" => "x" }]
    end

    it "counts health per pool and lists the given targets, capped" do
      expect(described_class.targets(targets, targets.drop(1), 1)).to eq(<<~TEXT.chomp)
        targets: 1 down, 1 unknown, 1 up in 2 pools
        pool node: 1 unknown
        pool pods: 1 down, 1 up
        DOWN  pods  http://b/metrics  {pod="b"}  last scrape 2026-11-13T12:00:01Z  error: connection refused
        ... 1 more targets not shown; narrow with pool
      TEXT
      expect(described_class.targets(targets, [targets.first], 5).lines.last)
        .to eq('UP  pods  http://a/metrics  {pod="a"}  last scrape 2026-11-13T12:00:00Z')
      expect(described_class.targets([], [], 5)).to eq("no targets")
    end
  end
end
