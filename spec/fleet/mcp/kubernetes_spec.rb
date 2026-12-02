# typed: false
# frozen_string_literal: true

require "openssl"
require "support/kubernetes_service"

RSpec.describe Fleet::MCP::Kubernetes do
  let(:now) { Time.utc(2026, 10, 31, 14, 20, 0) }

  describe Fleet::MCP::Kubernetes::Shape do
    it "cuts long annotations and messages, and leaves non-hash annotations alone" do
      trimmed = described_class.trim({ "metadata" => { "annotations" => { "note" => "x" * 250 } } })
      expect(trimmed.dig("metadata", "annotations", "note")).to end_with("... [250 chars]")
      expect(described_class.annotations("odd")).to eq("odd")
      expect(described_class.message("a\nb")).to eq("a b")
      expect(described_class.message("y" * 400)).to eq("#{'y' * 300}...")
    end

    it "gives ages in seconds, minutes, hours and days, and none for a bad or missing time" do
      ages = [now - 30, now - 600, now - 10_800, now - 400_000].map { |t| described_class.age(t.iso8601, now) }
      expect(ages).to eq(%w[30s 10m 3h 4d])
      expect([described_class.age(nil, now), described_class.age("yesterday", now)]).to eq(%w[<unknown> <unknown>])
    end

    it "writes label selectors from every expression operator" do
      selector = { "matchLabels" => { "app" => "a" },
                   "matchExpressions" => [{ "key" => "t", "operator" => "In", "values" => %w[x y] },
                                          { "key" => "u", "operator" => "NotIn", "values" => ["z"] },
                                          { "key" => "v", "operator" => "Exists" },
                                          { "key" => "w", "operator" => "DoesNotExist" }] }
      expect(described_class.selector(selector)).to eq("app=a,t in (x,y),u notin (z),v,!w")
      expect(described_class.selector(nil)).to eq("")
    end

    it "lists a template's images, and none without a spec" do
      expect(described_class.images({ "spec" => { "containers" => [{ "image" => "a" }, {}] } })).to eq("a")
      expect([described_class.images(nil), described_class.images({ "metadata" => {} })]).to eq(["", ""])
    end

    it "redacts Secrets anywhere in an answer, once" do
      answer = { "kind" => "List", "items" => [{ "kind" => "Secret", "data" => { "k" => "abcd" } },
                                               { "kind" => "ConfigMap", "data" => { "k" => "v" } }] }
      described_class.redact(answer)
      expect(answer["items"].map { |i| i["data"]["k"] }).to eq(["[redacted: 4 bytes]", "v"])
      forced = described_class.trim({ "data" => { "k" => "abc" }, "stringData" => { "s" => "x" } }, secret: true)
      expect(forced).to eq("data" => { "k" => "[redacted: 3 bytes]" }, "stringData" => { "s" => "[redacted: 1 bytes]" })
    end
  end

  describe Fleet::MCP::Kubernetes::Quantity do
    it "parses every suffix and exponent exactly" do
      expect(described_class.millicores("250m")).to eq(250)
      expect(described_class.millicores("1.5")).to eq(1500)
      expect(described_class.millicores("1e3")).to eq(1_000_000)
      expect(described_class.millicores("12345n")).to eq(1)
      expect(described_class.bytes("2Gi")).to eq(2 * (1024**3))
      expect(described_class.bytes("1k")).to eq(1000)
      expect(described_class.mebibytes(1)).to eq(1)
      expect([described_class.percent(1, 0), described_class.percent(1, 3)]).to eq([0, 33])
      expect { described_class.parse("lots") }.to raise_error(Fleet::MCP::Kubernetes::Error, /invalid quantity/)
    end
  end

  describe Fleet::MCP::Kubernetes::Columns do
    let(:resources) { Fleet::MCP::Kubernetes::Resources }

    it "renders statefulset, daemonset, service, job and node columns" do
      sts = described_class.render(resources.fetch("sts"), [{ "metadata" => { "name" => "db" },
                                                              "spec" => { "replicas" => 2 },
                                                              "status" => { "readyReplicas" => 1 } }], now)
      expect(sts).to match(%r{db\s+1/2})
      ds = described_class.render(resources.fetch("ds"), [{ "metadata" => { "name" => "a" }, "status" => {} }], now)
      expect(ds).to match(/a\s+0\s+0\s+0\s+0/)
      service = { "metadata" => { "name" => "web" },
                  "spec" => { "type" => "ClusterIP", "clusterIP" => "10.0.0.1",
                              "ports" => [{ "port" => 80 }, { "port" => 53, "protocol" => "UDP" }] } }
      svc = described_class.render(resources.fetch("svc"), [service], now)
      expect(svc).to match(%r{web\s+ClusterIP\s+10.0.0.1\s+80/TCP,53/UDP})
      job = described_class.render(resources.fetch("jobs"), [{ "metadata" => { "name" => "j" }, "status" => {} }], now)
      expect(job).to match(%r{j\s+0/1})
      node = { "metadata" => { "name" => "n", "labels" => { "zone" => "a" } }, "spec" => { "unschedulable" => true },
               "status" => {} }
      expect(described_class.render(resources.fetch("nodes"), [node],
                                    now)).to match(/n\s+NotReady,SchedulingDisabled\s+<none>/)
    end
  end

  describe Fleet::MCP::Kubernetes::Resources do
    it "finds core resources by discovery too, and builds paths for cluster-scoped ones" do
      discovery = { "resources" => [{ "name" => "widgets", "kind" => "Widget", "namespaced" => false }] }
      widget = described_class.discovered("v1", "widget", discovery)
      expect([widget.api_version, widget.canonical, widget.path(namespace: "x", name: "w")])
        .to eq(["v1", "widgets", "/api/v1/widgets/w"])
    end
  end

  describe Fleet::MCP::Kubernetes::Client do
    let(:client) { described_class.new(server: "https://k8s.test/", token: "secret-token") }

    it "never prints its token" do
      expect(client.inspect).to eq("#<Fleet::MCP::Kubernetes::Client server=https://k8s.test [REDACTED]>")
      expect(client.to_s).not_to include("secret-token")
    end

    it "answers {} for a body that is not an object, and errors without a Status body" do
      stub_request(:get, "https://k8s.test/a").to_return(status: 200, body: "[]")
      stub_request(:get, "https://k8s.test/b").to_return(status: 200, body: "not json")
      stub_request(:get, "https://k8s.test/c").to_return(status: 502, body: "bad gateway")
      expect([client.get("/a"), client.get("/b")]).to eq([{}, {}])
      expect { client.get("/c") }.to raise_error(Fleet::MCP::Kubernetes::ApiError,
                                                 "kubernetes GET /c returned HTTP 502: bad gateway")
    end

    it "wraps transport failures and rejects an unknown patch type" do
      stub_request(:get, "https://k8s.test/d").to_raise(Errno::ECONNREFUSED)
      expect { client.get("/d") }.to raise_error(Fleet::MCP::Kubernetes::Error, /request failed: Errno::ECONNREFUSED/)
      expect { client.patch("/x", {}, "yaml") }.to raise_error(Fleet::MCP::Kubernetes::Error, "unknown patch type yaml")
    end

    it "verifies TLS against the cluster's CA file or CA data, and speaks plain HTTP to a dev server" do
      key = OpenSSL::PKey::RSA.new(2048)
      cert = OpenSSL::X509::Certificate.new
      cert.version = 2
      cert.serial = 1
      cert.subject = cert.issuer = OpenSSL::X509::Name.parse("/CN=k8s-ca")
      cert.public_key = key.public_key
      cert.not_before = Time.now - 60
      cert.not_after = Time.now + 3600
      cert.sign(key, OpenSSL::Digest.new("SHA256"))
      with_data = described_class.new(server: "https://k8s.test", token: "t",
                                      ca_data: Base64.strict_encode64(cert.to_pem))
      http = with_data.send(:connection, URI("https://k8s.test/"))
      expect([http.use_ssl?, http.verify_mode, http.cert_store]).to match([true, OpenSSL::SSL::VERIFY_PEER,
                                                                           be_a(OpenSSL::X509::Store)])
      with_file = described_class.new(server: "https://k8s.test", token: "t", ca_file: "/etc/ca.crt")
      expect(with_file.send(:connection, URI("https://k8s.test/")).ca_file).to eq("/etc/ca.crt")
      expect(client.send(:connection, URI("http://k8s.test/")).use_ssl?).to be(false)
      broken = Base64.strict_encode64("-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----")
      bad = described_class.new(server: "https://k8s.test", token: "t", ca_data: broken)
      expect { bad.send(:connection, URI("https://k8s.test/")) }
        .to raise_error(Fleet::MCP::Kubernetes::Error, /CA is not a valid certificate/)
    end
  end

  describe Fleet::MCP::Kubernetes::Scope do
    let(:store) { Fleet::Registry::MemoryStore.new }

    define_method(:scope) do |args, plan: KubernetesService.plan(pins: {}, enums: { "namespace" => %w[a b] })|
      call = Fleet::MCP::RunContext::CallInfo.new(id: "toolu_1")
      context = Fleet::MCP::RunContext.new(run_id: "run_1", server: "kubernetes", plan: plan, call: call, store: store,
                                           credentials: nil)
      described_class.new(context: context, tool: "get", args: args, clusters: Fleet::KubernetesClusters.new({}),
                          connect: ->(_c, _t) { raise "unused" })
    end

    it "refuses a namespace outside the agent's own even when the call skipped check!, and defaults to an only one" do
      pods = Fleet::MCP::Kubernetes::Resources.fetch("pods")
      expect { scope({ "namespace" => "c" }).namespace(pods) }
        .to raise_error(Fleet::MCP::RunContext::Refused, "kubernetes.get: namespace c is outside this agent's " \
                                                         "namespaces (a, b)")
      only = KubernetesService.plan(pins: {}, enums: { "namespace" => ["a"] })
      expect(scope({}, plan: only).namespace(pods)).to eq("a")
    end
  end
end
