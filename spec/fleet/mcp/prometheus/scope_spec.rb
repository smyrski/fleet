# typed: false
# frozen_string_literal: true

require "fleet/mcp/prometheus"

RSpec.describe Fleet::MCP::Prometheus::Scope do
  let(:scope) { described_class.parse(' namespace = "payments" ') }

  describe ".parse" do
    it "reads one equality matcher and refuses anything else" do
      expect([scope.label, scope.value, scope.to_s, scope.selector])
        .to eq(["namespace", "payments", 'namespace="payments"', '{namespace="payments"}'])
      ['namespace=~"pay.*"', "namespace=payments", 'namespace="pay\\"ments"', ""].each do |text|
        expect { described_class.parse(text) }.to raise_error(described_class::Error, /must look like/)
      end
    end
  end

  describe "#match?" do
    it "matches label sets that carry the value" do
      expect(scope.match?({ "namespace" => "payments", "pod" => "a" })).to be(true)
      expect(scope.match?({ "namespace" => "web" })).to be(false)
      expect(scope.match?(nil)).to be(false)
    end
  end

  describe "#check!" do
    it "passes queries whose every selector carries the matcher" do
      [
        'up{namespace="payments"}',
        'sum by (pod) (rate(http_requests_total{namespace="payments",code=~"5.."}[5m])) / ignoring(code) ' \
        'group_left sum(rate(x{namespace="payments"}[5m:1m] offset 1h))',
        'histogram_quantile(0.99, sum by (le) (rate(b{namespace="payments"}[5m])))',
        'x{namespace="payments"} @ start()',
        '{"http.requests", namespace="payments"}',
        "{namespace='payments'} and {namespace=`payments`}",
        'absent(up{namespace="payments"}) or vector(1)',
        'a{namespace="payments"} > bool 3',
        'a{namespace="payments"} == bool 3',
        'a{namespace="payments"} and on(pod) b{namespace="payments"}',
        'a{namespace="payments"} * on(pod) group_left(node) b{namespace="payments"}',
        'a{namespace="payments"} * ignoring(x) group_right b{namespace="payments"}',
        'sum(rate(a{namespace="payments"}[5m])) without (pod)',
        'a{namespace="payments"} offset -5m',
        "topk(5, a{namespace=\"payments\"} # a comment\n)",
        'a{namespace="payments"} atan2 Inf',
        "sum(a{namespace='payments'}) BY (x) unless 1 or \"s\"",
        '{namespace="payments", namespace="payments" or namespace="payments", job="api"}',
        "-0x1F + .5e3 * 1h30m",
        '{namespace="payments", "service.name"="checkout",}'
      ].each { |query| expect(scope.allows?(query)).to be(true), query }
    end

    it "refuses a selector without the matcher, naming it" do
      expect { scope.check!("sum(rate(http_requests_total[5m]))") }
        .to raise_error(described_class::Error,
                        'http_requests_total has no namespace="payments" matcher; every selector must carry it')
      expect { scope.check!('{job="api"}') }.to raise_error(described_class::Error, /\Aa selector has no/)
    end

    it "refuses everything that could read outside the scope, or that it cannot read" do
      [
        "up",
        '{namespace="payments" or job="x"}',
        'up{namespace=~"payments"}',
        'up{namespace!="payments"}',
        'info(up{namespace="payments"}, {k8s="x"})',
        "rate(by[5m])", "sum(offset)", "count(and)", "sum(start)",
        'a{namespace="payments"} and and',
        "group_left", "bool", "on", "and up", "offset 5m",
        'up{namespace="pay\\x6dents"}',
        'up{namespace="payments"', "x]", "(x}", "sum(up[5m)",
        'up{namespace="payments"} ~ 1',
        'up{namespace="payments" job="a"}', "up{namespace=}", "up{namespace", "up{5}", "up{namespace=\"payments\"}{",
        'a{namespace="payments"} + offset'
      ].each { |query| expect(scope.allows?(query)).to be(false), query }
      expect { scope.check!("up ~") }.to raise_error(described_class::Error, /cannot read the query at "~"/)
      expect { scope.check!('x{namespace="payments"}[5m') }.to raise_error(described_class::Error, /unclosed \[/)
      expect { scope.check!("{") }.to raise_error(described_class::Error, /unclosed \{/)
      expect { scope.check!('x{namespace="payments"}}') }.to raise_error(described_class::Error, /unbalanced \}/)
    end
  end
end
