# typed: false
# frozen_string_literal: true

require "support/kubernetes_service"

RSpec.describe Fleet::MCP::Kubernetes::Server do
  let(:fake) { FakeKubernetes.new }
  let(:store) { Fleet::Registry::MemoryStore.new }
  let(:plan) { KubernetesService.plan }
  let(:leased) { [] }
  let(:credentials) do
    instance_double(Fleet::MCP::ServiceCredentials).tap do |double|
      allow(double).to receive(:lease) do |_run, spec|
        leased << spec.name
        KubernetesService.lease(spec)
      end
    end
  end
  let(:clusters) do
    Fleet::KubernetesClusters.new("default" => Fleet::KubernetesClusters::Cluster.new(name: "default",
                                                                                      server: KubernetesService::SERVER))
  end
  let(:slept) { [] }
  let(:clock) { [0] }
  let(:service) do
    sleeper = lambda do |ms|
      slept << ms
      clock[0] += ms
    end
    described_class.new(clusters: clusters, clock: -> { FakeKubernetes::NOW }, clock_ms: -> { clock[0] },
                        sleeper: sleeper)
  end
  let(:mcp) { service.build }

  before { stub_request(:any, /k8s\.test/).to_rack(fake) }

  define_method(:context) do |call_id: "toolu_1", token: nil, key: "run_1:3:toolu_1", plan: self.plan|
    call = Fleet::MCP::RunContext::CallInfo.new(id: call_id, approval_token: token, idempotency_key: key)
    Fleet::MCP::RunContext.new(run_id: "run_1", server: "kubernetes", plan: plan, call: call, store: store,
                               credentials: credentials, clock: -> { Time.utc(2026, 11, 13, 12) })
  end

  # A token for `call_id` as control issues it for a granted approval.
  define_method(:approve) do |tool, args, call_id: "toolu_1"|
    token, digest = Fleet::Registry::ApprovalTokens.mint
    store.approval_tokens.issue(Fleet::Registry::ApprovalTokenRecord.new(
                                  digest: digest, approval_id: "run_1:3:#{call_id}", run_id: "run_1",
                                  call_id: call_id, tool: tool, issued_at: "2026-11-13T11:00:00Z",
                                  expires_at: "2026-11-13T13:00:00Z",
                                  args_digest: Fleet::Registry::ApprovalTokens.args_digest(args, plan_pins(tool))
                                ))
    token
  end

  define_method(:plan_pins) { |tool| plan.tools.find { |t| t.name == "kubernetes__#{tool}" }.pinned_arguments.keys }

  define_method(:call) do |tool, args = {}, ctx: context, pinned: true|
    full = pinned ? plan_args(tool, ctx.plan).merge(args) : args
    request = { jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: tool, arguments: full } }
    result = JSON.parse(mcp.handle_json(request.to_json, auth_info: ctx))["result"]
    [result["isError"] == true, result.dig("content", 0, "text")]
  end

  define_method(:plan_args) { |tool, p| p.tools.find { |t| t.name == "kubernetes__#{tool}" }&.pinned_arguments || {} }

  describe "the catalog's tools" do
    it "serves every catalog tool, with the catalog's schemas open to injected pins" do
      listed = JSON.parse(mcp.handle_json({ jsonrpc: "2.0", id: 1, method: "tools/list" }.to_json))
      tools = listed.dig("result", "tools").to_h { |t| [t["name"], t] }
      expect(tools.keys).to eq(KubernetesService::CATALOG.dig("spec", "tools").keys)
      expect(tools.values.map { |t| t["inputSchema"].key?("additionalProperties") }.uniq).to eq([false])
    end

    it "serves runs only" do
      request = { jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "get", arguments: { kind: "pods" } } }
      result = JSON.parse(mcp.handle_json(request.to_json))["result"]
      expect(result["isError"]).to be(true)
      expect(result.dig("content", 0, "text")).to include("serves runs only")
    end

    it "keeps time and sleeps with the process clock by default" do
      plain = described_class.new(clusters: clusters)
      expect(plain.instance_variable_get(:@clock_ms).call).to be_a(Integer)
      expect { plain.instance_variable_get(:@sleeper).call(0) }.not_to raise_error
    end

    it "is built from the environment, and not at all without a cluster" do
      built = described_class.from_env({ "FLEET_K8S_SERVER" => "https://k8s.test", "FLEET_K8S_MAX_BYTES" => "10" })
      expect(built.build.tools.keys).to include("get", "drain", "request")
      expect { described_class.from_env({}) }.to raise_error(Fleet::KubernetesClusters::Error, /no Kubernetes/)
    end
  end

  describe "reads" do
    it "lists pods as rows and presents the run's leased token for the credential's cluster" do
      error, text = call("get", { kind: "po", label_selector: "app=checkout" })
      expect(error).to be(false)
      expect(text.lines.first).to match(/\ANAME\s+READY\s+STATUS\s+RESTARTS\s+AGE\s+NODE/)
      expect(text).to include("checkout-7d9f8c6b5-x2k4q", "0/1", "CrashLoopBackOff", "7", "2d", "node-b")
      expect(fake.requests.last.path).to eq("/api/v1/namespaces/payments/pods")
      expect(fake.requests.last.query).to include("labelSelector" => "app=checkout", "limit" => "100")
      expect(fake.requests.map(&:authorization).uniq).to eq(["Bearer token-k8s-ro"])
      expect(leased).to eq(["k8s-ro"])
    end

    it "shows one object trimmed of noise, and a Secret's keys without their values" do
      _, deployment = call("get", { kind: "Deployment", name: "checkout" })
      expect(deployment).to include("name: checkout", "deployment.kubernetes.io/revision: '3'")
      expect(deployment).not_to include("last-applied", "managedFields")
      _, secret = call("get", { kind: "secrets", name: "checkout-db" })
      expect(secret).to include("password: \"[redacted: 28 bytes]\"")
      expect(secret).not_to include("c3VwZXI")
      _, secrets = call("get", { kind: "secret" })
      expect(secrets).to match(/checkout-db\s+Opaque\s+1/)
    end

    it "lists the other kinds' columns and marks more results" do
      expect(call("get", { kind: "deploy" }).last).to match(%r{checkout\s+2/3\s+3\s+2})
      expect(call("get", { kind: "rs" }).last).to match(/checkout-7d9f8c6b5\s+3\s+3\s+3/)
      expect(call("get", { kind: "cm" }).last).to match(/checkout-config\s+1/)
      expect(call("get", { kind: "events", limit: 1 }).last).to include("[more objects exist")
      expect(call("get", { kind: "services" }).last).to eq("No services found.")
    end

    it "finds a kind it does not know through discovery" do
      fake.objects << { "kind" => "ServiceMonitor", "metadata" => { "name" => "checkout", "namespace" => "payments",
                                                                    "creationTimestamp" => "2026-10-31T14:19:00Z" } }
      error, text = call("get", { kind: "servicemonitors", api_version: "monitoring.coreos.com/v1" })
      expect([error, text]).to eq([false, "NAME      AGE\ncheckout  60s"])
      expect(call("get", { kind: "widgets", api_version: "monitoring.coreos.com/v1" }))
        .to eq([true, "monitoring.coreos.com/v1 has no resource widgets"])
      expect(call("get", { kind: "widgets" }).last).to include("unknown kind widgets; give its plural and api_version")
      expect(call("get", { kind: "" }).last).to eq("kind is required")
    end

    it "describes a pod with its owner chain and events, and a deployment with its revisions and pods" do
      _, pod = call("describe", { kind: "pod", name: "checkout-7d9f8c6b5-x2k4q" })
      expect(pod).to include("Owner chain: Pod/checkout-7d9f8c6b5-x2k4q <- ReplicaSet/checkout-7d9f8c6b5 <- " \
                             "Deployment/checkout", "BackOff", "Pulled")
      _, deployment = call("describe", { kind: "deployments", name: "checkout" })
      expect(deployment).to include("Owner chain: Deployment/checkout", "Events:\n<none>", "ReplicaSets:",
                                    "Pods: 3 (Running 2, CrashLoopBackOff 1); restarts 7")
      expect(deployment).to match(/checkout-5c8d7b4f2\s+2\s+0\s+0\s+registry.internal/)
    end

    it "stops an owner chain at an owner it cannot find or does not know" do
      _, ledger = call("describe", { kind: "pods", name: "ledger-0", namespace: "ledger" },
                       ctx: context(plan: KubernetesService.plan(pins: {})))
      expect(ledger).to include("Owner chain: Pod/ledger-0 <- StatefulSet/ledger <- (not found)")
      fake.objects.find { |o| o.dig("metadata", "name") == "ledger-0" }["metadata"]["ownerReferences"] =
        [{ "kind" => "Widget", "name" => "w", "controller" => true }]
      _, odd = call("describe", { kind: "pods", name: "ledger-0", namespace: "ledger" },
                    ctx: context(plan: KubernetesService.plan(pins: {})))
      expect(odd).to include("Owner chain: Pod/ledger-0 <- Widget/w\n")
    end

    it "describes a statefulset's pods without ReplicaSets" do
      fake.objects << { "kind" => "StatefulSet",
                        "metadata" => { "name" => "db", "namespace" => "payments", "uid" => "s" },
                        "spec" => { "selector" => { "matchExpressions" => [{ "key" => "app", "operator" => "In",
                                                                             "values" => ["db"] }] } } }
      _, text = call("describe", { kind: "sts", name: "db" })
      expect(text).to include("Pods: 0 (none); restarts 0", "No pods found.")
      expect(text).not_to include("ReplicaSets:")
    end

    it "lists recent warnings, or every event, for a namespace or one object" do
      _, warnings = call("events", {})
      expect(warnings).to include("BackOff", "pod/checkout-7d9f8c6b5-x2k4q", "31")
      expect(warnings).not_to include("Pulled", "an old warning")
      _, all = call("events", { all: true, kind: "pod", name: "checkout-7d9f8c6b5-x2k4q", since: "1d" })
      expect(all).to include("Pulled", "BackOff")
      expect(fake.requests.last.query["fieldSelector"])
        .to eq("involvedObject.name=checkout-7d9f8c6b5-x2k4q,involvedObject.kind=Pod")
      expect(call("events", { since: "1s" }).last).to eq("No warning events since 2026-10-31T14:19:59Z.")
      expect(call("events", { all: true, since: "1s" }).last).to eq("No events since 2026-10-31T14:19:59Z.")
      expect(call("events", { since: "soon" }).last).to include("invalid duration")
    end

    it "reports each pod's state, last termination and failing conditions" do
      _, one = call("pod_status", { name: "checkout-7d9f8c6b5-x2k4q" })
      expect(one).to include("pod/checkout-7d9f8c6b5-x2k4q uid=uid-checkout-7d9f8c6b5-x2k4q node=node-b " \
                             "phase=Running status=CrashLoopBackOff ready=0/1 restarts=7 age=2d",
                             "condition Ready=False ContainersNotReady:",
                             "checkout: waiting CrashLoopBackOff: back-off 5m0s restarting failed " \
                             "container=checkout; ready=false; restarts=7; last terminated OOMKilled exit 137 at " \
                             "2026-10-31T13:56:03Z")
      _, many = call("pod_status", { label_selector: "app=checkout" })
      expect(many.scan(%r{^pod/}).size).to eq(3)
      expect(many).to include("checkout: running since 2026-10-29T10:00:05Z; ready=true; restarts=0")
      expect(call("pod_status", { label_selector: "app=none" }).last).to eq("No pods found.")
    end

    it "shows a container that is terminated, an init container, and one in no known state" do
      pod = fake.objects.find { |o| o.dig("metadata", "name") == "checkout-7d9f8c6b5-p9r2m" }
      pod["status"]["initContainerStatuses"] =
        [{ "name" => "migrate", "state" => { "terminated" => { "exitCode" => 0 } } }]
      pod["status"]["containerStatuses"] << { "name" => "sidecar", "state" => {} }
      pod["status"]["containerStatuses"] << { "name" => "waiter",
                                              "state" => { "waiting" => { "reason" => "Pending" } } }
      pod["metadata"]["deletionTimestamp"] = "2026-10-31T14:19:00Z"
      _, text = call("pod_status", { name: "checkout-7d9f8c6b5-p9r2m" })
      expect(text).to include("status=Terminating", "init:migrate: terminated Unknown exit 0 at ;",
                              "sidecar: state unknown;", "waiter: waiting Pending;")
    end

    it "reports a rollout's progress, conditions and revisions" do
      _, text = call("rollout_status", { name: "checkout" })
      expect(text).to include("deployment/checkout: waiting, 2 of 3 updated replicas available",
                              "condition Available=True MinimumReplicasAvailable", "current revision: 3",
                              "Revisions (* current):")
      expect(text).to match(/3 \*\s+checkout-7d9f8c6b5\s+registry.internal\S+v2.14.0\s+deploy v2.14.0/)
      expect(call("rollout_status",
                  { name: "checkout", kind: "job" }).last).to include("Invalid arguments: value at `/kind`")
    end

    it "explains every deployment rollout state" do
      deployment = fake.objects.find { |o| o["kind"] == "Deployment" }
      status = deployment["status"]
      verdict = -> { call("rollout_status", { name: "checkout" }).last.lines.first.chomp }
      status["availableReplicas"] = 3
      expect(verdict.call).to eq("deployment/checkout: successfully rolled out")
      status["replicas"] = 4
      expect(verdict.call).to eq("deployment/checkout: waiting, 1 old replicas pending termination")
      status["updatedReplicas"] = 1
      expect(verdict.call).to eq("deployment/checkout: waiting, 1 of 3 new replicas updated")
      status["conditions"] << { "type" => "Progressing", "status" => "False", "reason" => "ProgressDeadlineExceeded" }
      expect(verdict.call).to eq("deployment/checkout: exceeded its progress deadline")
      deployment["metadata"]["generation"] = 5
      expect(verdict.call).to eq("deployment/checkout: waiting for the spec update to be observed")
    end

    it "reports statefulset and daemonset rollouts from their controller revisions" do
      fake.objects.concat(workloads)
      _, sts = call("rollout_status", { kind: "statefulset", name: "db" })
      expect(sts).to include("statefulset/db: waiting, 1 of 2 pods ready", "current revision: 2")
      expect(sts).to match(/2 \*\s+db-2\s+db:2/)
      db = fake.objects.find { |o| o["kind"] == "StatefulSet" }
      db["status"]["readyReplicas"] = 2
      expect(call("rollout_status", { kind: "statefulset", name: "db" }).last)
        .to include("statefulset/db: waiting, 1 of 2 pods at revision db-2")
      db["status"]["currentRevision"] = "db-2"
      expect(call("rollout_status", { kind: "statefulset", name: "db" }).last)
        .to include("rolling update complete, 2 pods at revision db-2")
      db["status"]["updateRevision"] = "db-9"
      expect(call("rollout_status", { kind: "statefulset", name: "db" }).last).to include("current revision: 2")
      _, ds = call("rollout_status", { kind: "daemonset", name: "agent" })
      expect(ds).to include("daemonset/agent: waiting, 1 of 2 pods updated", "current revision: 1")
      agent = fake.objects.find { |o| o["kind"] == "DaemonSet" }
      agent["status"]["updatedNumberScheduled"] = 2
      expect(call("rollout_status",
                  { kind: "daemonset", name: "agent" }).last).to include("1 of 2 updated pods available")
      agent["status"]["numberAvailable"] = 2
      expect(call("rollout_status", { kind: "daemonset", name: "agent" }).last).to include("successfully rolled out")
      fake.objects.reject! { |o| o["kind"] == "ControllerRevision" }
      expect(call("rollout_status",
                  { kind: "daemonset", name: "agent" }).last).to include("current revision: 0", "<none>")
    end

    it "shows nodes, one node's conditions and allocation, and refuses nothing for node tools under a namespace pin" do
      _, all = call("node_status", {})
      expect(all).to match(/node-a\s+Ready\s+worker\s+v1.31.2/)
      expect(all).to include("node-a: no pressure; taints: none",
                             "node-b: MemoryPressure=True; taints: dedicated=payments:NoSchedule")
      _, one = call("node_status", { name: "node-a" })
      expect(one).to include("MemoryPressure=False", "Taints: none", "Unschedulable: false",
                             "Allocated (requests of 3 pods):", "cpu: 1000m of 3920m allocatable (25%)",
                             "memory: 2048Mi of 15360Mi allocatable (13%)", "pods: 3 of 110")
      expect(call("node_status", { label_selector: "none=x" }).last).to eq("No nodes found.")
    end

    it "shows usage from metrics-server, and says so when it is missing" do
      expect(call("top", { target: "pods" }).last).to match(/checkout-7d9f8c6b5-p9r2m\s+250m\s+512Mi/)
      expect(call("top", { target: "pods", name: "checkout-7d9f8c6b5-p9r2m" }).last.lines.size).to eq(2)
      expect(call("top", { target: "nodes" }).last).to match(/node-a\s+1250m\s+6144Mi/)
      expect(call("top", { target: "nodes", name: "node-a" }).last).to match(/node-a\s+1250m/)
      fake.objects.reject! { |o| o["kind"] == "Pod" }
      expect(call("top", { target: "pods" }).last).to eq("No pod metrics found.")
      fake.metrics = false
      expect(call("top", { target: "nodes" })).to eq([true, "metrics are not available: metrics-server " \
                                                            "(metrics.k8s.io) is not installed or not ready in " \
                                                            "this cluster (HTTP 404)"])
    end

    it "covers the edges: unknown event kinds, events without times, workloads without history, empty node metrics" do
      fake.objects << { "kind" => "Event", "metadata" => { "name" => "e", "namespace" => "payments" },
                        "type" => "Warning", "reason" => "Odd",
                        "involvedObject" => { "kind" => "Widget", "name" => "w" } }
      expect(call("events", { kind: "Widget", name: "w" }).last).to include("<unknown>", "widget/w")
      fake.objects.reject! { |o| o["kind"] == "ReplicaSet" }
      expect(call("describe", { kind: "deploy", name: "checkout" }).last).to include("ReplicaSets:\n<none>")
      _, node_b = call("node_status", { name: "node-b" })
      expect(node_b).to include("Taints: dedicated=payments:NoSchedule")
      fake.objects.find do |o|
        o.dig("metadata", "name") == "node-b"
      end["spec"]["taints"] = [{ "key" => "k", "effect" => "NoExecute" }]
      expect(call("node_status", { name: "node-b" }).last).to include("Taints: k:NoExecute")
      allow(fake).to receive(:metrics_answer).and_return(fake.json(200, { "items" => [] }))
      expect(call("top", { target: "nodes" }).last).to eq("No node metrics found.")
    end

    it "reads statefulset revisions without labels or a matching update revision" do
      fake.objects.concat(workloads)
      db = fake.find("statefulsets", "payments", "db")
      db["status"]["updateRevision"] = "gone"
      fake.objects.reject! { |o| o["kind"] == "ControllerRevision" }
      expect(call("rollout_status", { kind: "statefulset", name: "db" }).last).to include("current revision: 0")
      rs = fake.find("replicasets", "payments", "checkout-5c8d7b4f2")
      rs["spec"]["template"].delete("metadata")
      expect(call("rollout_status", { name: "checkout" }).last).to include("checkout-5c8d7b4f2")
    end

    it "relays other API errors" do
      fake.tokens = ["someone-else"]
      error, text = call("get", { kind: "pods" })
      expect([error, text]).to eq([true, "kubernetes GET /api/v1/namespaces/payments/pods returned HTTP 401 " \
                                         "Unauthorized: invalid bearer token"])
      expect(call("top", { target: "nodes" }).last).to include("HTTP 401")
      expect(call("node_status", {}).last).to include("HTTP 401")
    end

    it "caps the answer" do
      capped = described_class.new(clusters: clusters, max_bytes: 40, clock: -> { FakeKubernetes::NOW }).build
      request = { jsonrpc: "2.0", id: 1, method: "tools/call",
                  params: { name: "get", arguments: { kind: "pods", namespace: "payments" } } }
      text = JSON.parse(capped.handle_json(request.to_json, auth_info: context)).dig("result", "content", 0, "text")
      expect(text).to start_with("NAME").and include("[truncated:")
    end
  end

  describe "the plan's limits" do
    it "refuses a namespace other than the pinned one, cluster-scoped kinds and listings across namespaces" do
      expect(call("get", { kind: "pods", namespace: "ledger" }).last)
        .to eq('kubernetes.get: namespace is pinned to "payments" for this agent')
      expect(call("get", { kind: "nodes" }).last)
        .to eq("kubernetes.get: Node is cluster-scoped is outside this agent's namespaces (payments)")
      expect(call("get", { kind: "pods", all_namespaces: true }).last)
        .to eq("kubernetes.get: listing across namespaces is outside this agent's namespaces (payments)")
      expect(fake.requests).to be_empty
    end

    it "keeps calls inside an enum of namespaces and requires one to be named" do
      ctx = context(plan: KubernetesService.plan(pins: {}, enums: { "namespace" => %w[payments ledger] }))
      expect(call("get", { kind: "pods", namespace: "ledger" }, ctx: ctx).last).to include("ledger-0")
      expect(call("get", { kind: "pods", namespace: "kube-system" }, ctx: ctx).last)
        .to eq('kubernetes.get: namespace must be one of ["payments","ledger"]')
      expect(call("get", { kind: "pods" }, ctx: ctx).last)
        .to eq("kubernetes.get: namespace is required (one of payments, ledger)")
    end

    it "uses the credential's namespace, all namespaces and cluster-scoped kinds when nothing is pinned" do
      ctx = context(plan: KubernetesService.plan(pins: {}))
      expect(call("get", { kind: "pods" }, ctx: ctx).last).to include("checkout-7d9f8c6b5-p9r2m")
      expect(call("get", { kind: "pods", all_namespaces: true }, ctx: ctx).last).to match(/\ANAMESPACE\s+NAME/)
      expect(call("get", { kind: "nodes" }, ctx: ctx).last).to include("node-a")
    end

    it "requires a namespace when the credential names none" do
      allow(credentials).to receive(:lease) do |_r, spec|
        Fleet::MCP::Lease.new(name: spec.name, engine: "kubernetes", fields: { "token" => "t" })
      end
      expect(call("get", { kind: "pods" }, ctx: context(plan: KubernetesService.plan(pins: {}))).last)
        .to eq("kubernetes.get: namespace is required")
    end

    it "refuses a tool the run was not given, and a name that could change the request path" do
      plan = KubernetesService.plan
      reads = Fleet::Contracts::RunPlan.from_hash(plan.to_h.merge("tools" => plan.to_h["tools"].first(1)))
      expect(call("describe", { kind: "pods", name: "x" }, ctx: context(plan: reads)).last)
        .to eq("run run_1 may not call kubernetes.describe")
      expect(call("get", { kind: "pods", name: "../secrets/x" }).last).to eq('invalid name "../secrets/x"')
    end

    it "runs only against the credential's cluster, and the cluster the agent pinned" do
      ctx = context(plan: KubernetesService.plan(pins: { "namespace" => "payments", "cluster" => "eu" }))
      expect(call("get", { kind: "pods" }, ctx: ctx).last)
        .to eq("kubernetes.get: the credential is for cluster default, not eu")
      eu = context(plan: KubernetesService.plan(cluster: "eu"))
      expect(call("get", { kind: "pods" }, ctx: eu).last)
        .to eq("cluster eu is not configured on this platform (known: default)")
    end
  end

  describe "writes" do
    let(:plan) { KubernetesService.plan(gated: false) }

    it "scales to an absolute count, and does nothing when it is already there" do
      expect(call("scale",
                  { name: "checkout", replicas: 5 }).last).to eq("deployment/checkout scaled from 3 to 5 replicas")
      expect(fake.writes.last.path).to eq("/apis/apps/v1/namespaces/payments/deployments/checkout/scale")
      expect(fake.writes.last.authorization).to eq("Bearer token-k8s-rw")
      expect(call("scale", { name: "checkout", replicas: 5 }, ctx: context(call_id: "toolu_2")).last)
        .to eq("deployment/checkout already has 5 replicas")
      expect(call("scale",
                  { name: "checkout", replicas: 1,
                    kind: "daemonset" }).last).to include("Invalid arguments: value at `/kind`")
    end

    it "restarts a workload once per call, marking it with the call" do
      expect(call("rollout_restart", { name: "checkout" }).last)
        .to eq("deployment/checkout restarted (kubectl.kubernetes.io/restartedAt=2026-10-31T14:20:00Z)")
      deployment = fake.find("deployments", "payments", "checkout")
      expect(deployment.dig("spec", "template", "metadata", "annotations"))
        .to eq("kubectl.kubernetes.io/restartedAt" => "2026-10-31T14:20:00Z")
      expect(deployment.dig("metadata", "annotations", "fleet.dev/tool-call")).to eq("run_1/toolu_1")
      expect(call("rollout_restart",
                  { name: "checkout" }).last).to eq("deployment/checkout was already restarted by this call")
      deployment["spec"]["paused"] = true
      expect(call("rollout_restart", { name: "checkout" }, ctx: context(call_id: "toolu_2")).last)
        .to eq("deployment/checkout is paused; resume it before restarting")
    end

    it "restarts without a marker when the call has no id" do
      expect(call("rollout_restart", { name: "checkout" }, ctx: context(call_id: nil)).last).to include("restarted")
      expect(fake.find("deployments", "payments", "checkout").dig("metadata",
                                                                  "annotations")).not_to have_key("fleet.dev/tool-call")
    end

    it "rolls a deployment back to the previous revision as kubectl does, once" do
      expect(call("rollout_undo", { name: "checkout" }).last)
        .to eq("deployment/checkout rolled back to revision 2 (registry.internal/payments/checkout:v2.13.2)")
      patch = fake.writes.last
      expect(patch.content_type).to eq("application/json-patch+json")
      ops = JSON.parse(patch.body)
      expect(ops.map do |o|
        [o["op"], o["path"]]
      end).to eq([%w[test /metadata/resourceVersion], %w[replace /spec/template],
                  %w[add /metadata/annotations]])
      expect(ops[1]["value"]["metadata"]["labels"]).to eq("app" => "checkout")
      expect(ops[2]["value"]).to eq("deployment.kubernetes.io/revision" => "3",
                                    "kubectl.kubernetes.io/last-applied-configuration" => "{\"huge\":true}",
                                    "kubernetes.io/change-cause" => "deploy v2.13.2",
                                    "fleet.dev/tool-call" => "run_1/toolu_1")
      deployment = fake.find("deployments", "payments", "checkout")
      expect(deployment.dig("metadata", "annotations", "deployment.kubernetes.io/revision")).to eq("4")
      writes = fake.writes.size
      expect(call("rollout_undo",
                  { name: "checkout" }).last).to eq("deployment/checkout was already rolled back by this call")
      expect(fake.writes.size).to eq(writes)
    end

    it "rolls back to a named revision, and refuses unknown, missing and no-op revisions" do
      expect(call("rollout_undo", { name: "checkout", to_revision: 3 }).last)
        .to eq("deployment/checkout skipped rollback: the current template already matches revision 3")
      expect(call("rollout_undo", { name: "checkout", to_revision: 9 }).last)
        .to eq("deployment/checkout has no revision 9 (on record: 2, 3)")
      fake.objects.reject! { |o| o.dig("metadata", "name") == "checkout-5c8d7b4f2" }
      expect(call("rollout_undo",
                  { name: "checkout" }).last).to eq("deployment/checkout has no previous revision (on record: 3)")
      fake.find("deployments", "payments", "checkout")["spec"]["paused"] = true
      expect(call("rollout_undo", { name: "checkout" }).last).to include("is paused")
    end

    it "rolls statefulsets and daemonsets back through their controller revisions" do
      fake.objects.concat(workloads)
      expect(call("rollout_undo", { kind: "statefulset", name: "db" }).last)
        .to eq("statefulset/db rolled back to revision 1 (db:1)")
      expect(fake.writes.last.content_type).to eq("application/strategic-merge-patch+json")
      db = fake.find("statefulsets", "payments", "db")
      expect(db.dig("spec", "template", "spec", "containers", 0, "image")).to eq("db:1")
      expect(db.dig("metadata", "annotations", "fleet.dev/tool-call")).to eq("run_1/toolu_1")
      expect(call("rollout_undo", { kind: "daemonset", name: "agent" }, ctx: context(call_id: "toolu_2")).last)
        .to eq("daemonset/agent has no previous revision (on record: 1)")
    end

    it "cordons and uncordons a node, idempotently" do
      expect(call("cordon", { name: "node-a" }).last).to eq("node/node-a cordoned")
      expect(fake.find("nodes", nil, "node-a").dig("spec", "unschedulable")).to be(true)
      expect(call("cordon", { name: "node-a" }).last).to eq("node/node-a already cordoned")
      expect(call("uncordon", { name: "node-a" }).last).to eq("node/node-a uncordoned")
      expect(call("uncordon", { name: "node-a" }).last).to eq("node/node-a already uncordoned")
    end

    it "deletes the pod it found, never a replacement" do
      expect(call("delete_pod", { name: "checkout-7d9f8c6b5-x2k4q", grace_period_seconds: 0 }).last)
        .to eq("pod/checkout-7d9f8c6b5-x2k4q deleted (uid uid-checkout-7d9f8c6b5-x2k4q)")
      expect(JSON.parse(fake.writes.last.body))
        .to include("preconditions" => { "uid" => "uid-checkout-7d9f8c6b5-x2k4q" }, "gracePeriodSeconds" => 0)
      expect(call("delete_pod", { name: "checkout-7d9f8c6b5-x2k4q" }).last)
        .to eq("pod/checkout-7d9f8c6b5-x2k4q not found; nothing to delete")
      expect(call("delete_pod", { name: "checkout-7d9f8c6b5-p9r2m", uid: "old" }).last)
        .to eq("pod/checkout-7d9f8c6b5-p9r2m was replaced (uid uid-checkout-7d9f8c6b5-p9r2m, not old); not deleted")
    end

    it "reports a pod that went or was replaced between the read and the delete" do
      allow(fake).to receive(:delete_answer).and_return(fake.status(404, "NotFound", "gone"),
                                                        fake.status(409, "Conflict", "uid"),
                                                        fake.status(500, "InternalError", "boom"))
      expect(call("delete_pod",
                  { name: "checkout-7d9f8c6b5-p9r2m" }).last).to eq("pod/checkout-7d9f8c6b5-p9r2m is already gone")
      expect(call("delete_pod", { name: "checkout-7d9f8c6b5-p9r2m" }).last)
        .to eq("pod/checkout-7d9f8c6b5-p9r2m was replaced before the delete (uid uid-checkout-7d9f8c6b5-p9r2m is " \
               "gone); not deleted")
      expect(call("delete_pod", { name: "checkout-7d9f8c6b5-p9r2m" }).last).to include("HTTP 500 InternalError: boom")
      allow(fake).to receive(:get_answer).and_return(fake.status(500, "InternalError", "down"))
      expect(call("delete_pod", { name: "checkout-7d9f8c6b5-p9r2m" }).last).to include("HTTP 500")
    end
  end

  describe "approved writes" do
    it "leases the approval-gated credential only for the call that consumes its token, and runs it once" do
      args = { "name" => "checkout" }
      expect(call("rollout_undo",
                  args).last).to eq("kubernetes.rollout_undo needs this call's approval token; none was sent")
      expect(fake.writes).to be_empty
      token = approve("rollout_undo", args)
      first = call("rollout_undo", args, ctx: context(token: token))
      expect(first.last).to start_with("deployment/checkout rolled back to revision 2")
      expect(fake.writes.map(&:authorization)).to eq(["Bearer token-k8s-rw"])
      expect(call("rollout_undo", args, ctx: context(token: token))).to eq(first) # the same attempt, retried
      expect(fake.writes.size).to eq(1)
      replayed = call("rollout_undo", args, ctx: context(token: token, key: "run_1:3:toolu_1:2"))
      expect(replayed.last).to include("not valid for this call")
      expect(leased).to eq(["k8s-rw"])
    end
  end

  describe "drain" do
    let(:plan) { KubernetesService.plan(pins: {}, gated: false) }

    it "cordons, skips DaemonSet and mirror pods, evicts the rest through the Eviction API and waits" do
      fake.objects.reject! { |o| o.dig("metadata", "name") == "ledger-0" }
      fake.objects << pod_on("node-a", "agent-x", owner: "DaemonSet")
      fake.objects << pod_on("node-a", "static", owner: nil, annotations: { "kubernetes.io/config.mirror" => "x" })
      fake.blocked["payments/checkout-7d9f8c6b5-z8w1n"] = 1
      error, text = call("drain", { name: "node-a", delete_emptydir_data: true })
      expect(error).to be(false)
      expect(text).to eq("node/node-a cordoned\nskipped: payments/agent-x (DaemonSet), payments/static (mirror pod)\n" \
                         "evicted: payments/checkout-7d9f8c6b5-p9r2m, payments/checkout-7d9f8c6b5-z8w1n")
      expect(slept).to eq([5000])
      evictions = fake.writes.select { |w| w.path.end_with?("/eviction") }
      expect(JSON.parse(evictions.first.body)).to include("apiVersion" => "policy/v1", "kind" => "Eviction")
      expect(call("drain", { name: "node-a" }).last)
        .to eq("node/node-a already cordoned\nskipped: payments/agent-x (DaemonSet), payments/static (mirror pod)\n" \
               "drained: no pods to evict")
    end

    it "refuses unmanaged and emptyDir pods unless told, before changing anything" do
      expect(call("drain", { name: "node-a" }).last)
        .to eq("cannot drain node/node-a: payments/checkout-7d9f8c6b5-p9r2m (it has emptyDir data; pass " \
               "delete_emptydir_data to evict it); payments/checkout-7d9f8c6b5-z8w1n (it has emptyDir data; pass " \
               "delete_emptydir_data to evict it)")
      fake.objects << pod_on("node-b", "bare", owner: nil)
      expect(call("drain", { name: "node-b", delete_emptydir_data: true }).last)
        .to include("ledger/bare (no controller manages it; pass force to evict it)")
      expect(fake.writes).to be_empty
      expect(call("drain", { name: "node-b", delete_emptydir_data: true, force: true }).last).to include("evicted:")
    end

    it "refuses a node with pods outside the agent's namespaces" do
      pinned = context(plan: KubernetesService.plan(gated: false))
      expect(call("drain", { name: "node-a", delete_emptydir_data: true }, ctx: pinned).last)
        .to include("ledger/ledger-0 (namespace ledger is outside this agent's namespaces)")
    end

    it "reports pods a disruption budget still holds, pods still terminating, and failed evictions at the timeout" do
      fake.objects.reject! { |o| o.dig("metadata", "name") == "ledger-0" }
      fake.blocked["payments/checkout-7d9f8c6b5-z8w1n"] = 100
      allow(fake).to receive(:evict).and_wrap_original do |original, ns, name|
        next fake.status(500, "InternalError", "etcd") if name == "checkout-7d9f8c6b5-p9r2m"

        original.call(ns, name)
      end
      text = call("drain", { name: "node-a", delete_emptydir_data: true, timeout_seconds: 12 }).last
      expect(text).to include("not evicted after 12s: payments/checkout-7d9f8c6b5-p9r2m (kubernetes POST " \
                              "/api/v1/namespaces/payments/pods/checkout-7d9f8c6b5-p9r2m/eviction returned HTTP 500 " \
                              "InternalError: etcd), payments/checkout-7d9f8c6b5-z8w1n (a PodDisruptionBudget does " \
                              "not allow it yet)")
      expect(slept).to eq([5000, 5000, 5000])
    end

    it "waits for evicted pods to go and reports those still terminating" do
      fake.objects.reject! { |o| o.dig("metadata", "name") == "ledger-0" }
      allow(fake).to receive(:evict).and_return(fake.json(201, {}))
      text = call("drain", { name: "node-a", delete_emptydir_data: true, timeout_seconds: 2 }).last
      expect(text).to include("still terminating after 2s: payments/checkout-7d9f8c6b5-p9r2m")
      expect(slept).to eq([1000, 1000])
      allow(fake).to receive(:evict).and_return(fake.status(404, "NotFound", "gone"))
      expect(call("drain", { name: "node-a", delete_emptydir_data: true }, ctx: context(call_id: "toolu_2")).last)
        .to include("evicted: payments/checkout-7d9f8c6b5-p9r2m")
      allow(fake).to receive(:get_answer).and_wrap_original do |original, match, request, body|
        pod = match[:name] && match[:plural] == "pods"
        pod ? fake.status(500, "InternalError", "down") : original.call(match, request, body)
      end
      expect(call("drain", { name: "node-a", delete_emptydir_data: true }, ctx: context(call_id: "toolu_3")).last)
        .to include("HTTP 500")
    end
  end

  describe "request" do
    define_method(:allow_list) { { "configmaps" => %w[get list patch], "deploy" => ["get"], "secrets" => ["*"] } }
    let(:plan) { KubernetesService.plan(allow: allow_list, gated: false) }

    it "is off without an allowlist" do
      ctx = context(plan: KubernetesService.plan)
      expect(call("request", { verb: "get", resource: "configmaps", name: "x" }, ctx: ctx).last)
        .to include("kubernetes.request is off for this agent")
    end

    it "reads allowlisted resources with the read credential, and never a Secret's values" do
      _, config = call("request", { verb: "get", resource: "configmaps", name: "checkout-config" })
      expect(config).to include("LOG_LEVEL: info")
      _, listed = call("request", { verb: "list", resource: "secrets", label_selector: "a=b" })
      expect(listed).to include("kind: SecretList")
      _, secrets = call("request", { verb: "list", resource: "secrets" })
      expect(secrets).to include("[redacted: 28 bytes]")
      expect(secrets).not_to include("c3VwZXI")
      _, deployment = call("request",
                           { verb: "get", resource: "deployments", api_version: "apps/v1", name: "checkout" })
      expect(deployment).to include("kind: Deployment")
      expect(leased.uniq).to eq(["k8s-ro"])
    end

    it "refuses what the allowlist does not name and malformed calls" do
      expect(call("request", { verb: "delete", resource: "configmaps", name: "x" }).last)
        .to eq("kubernetes.request: delete on configmaps is not in this agent's allowlist (configmaps: " \
               "get/list/patch; deployments.apps: get; secrets: *)")
      expect(call("request", { verb: "get", resource: "pods", name: "x" }).last).to include("get on pods is not in")
      expect(call("request",
                  { verb: "watch", resource: "pods" }).last).to include("Invalid arguments: value at `/verb`")
      expect(call("request", { verb: "get", resource: "configmaps" }).last).to eq("get needs a name")
      expect(call("request", { verb: "list", resource: "configmaps", name: "x" }).last).to eq("list takes no name")
      expect(call("request", { verb: "patch", resource: "configmaps", name: "x" }).last).to eq("patch needs a body")
      expect(call("request", { verb: "get", resource: "", name: "x" }).last).to eq("resource is required")
      expect(call("request",
                  { verb: "get", resource: "widgets", name: "x" }).last).to include("unknown resource widgets")
      expect(fake.requests).to be_empty
    end

    it "checks a discovered resource against the allowlist by its real name" do
      ctx = context(plan: KubernetesService.plan(allow: { "servicemonitors.monitoring.coreos.com" => ["list"],
                                                          "servicemonitor.monitoring.coreos.com" => ["list"],
                                                          "cm" => ["list"] }))
      expect(call("request", { verb: "list", resource: "servicemonitors", api_version: "monitoring.coreos.com/v1" },
                  ctx: ctx).last).to eq("kind: ServiceMonitorList\napiVersion: v1\n")
      expect(call("request", { verb: "list", resource: "servicemonitor", api_version: "monitoring.coreos.com/v1" },
                  ctx: ctx).last).to include("kind: ServiceMonitorList")
      singular = { "servicemonitor.monitoring.coreos.com" => ["list"] }
      only_singular = context(plan: KubernetesService.plan(allow: singular))
      expect(call("request", { verb: "list", resource: "servicemonitor", api_version: "monitoring.coreos.com/v1" },
                  ctx: only_singular).last).to include("list on servicemonitors.monitoring.coreos.com is not in")
      core = context(plan: KubernetesService.plan(allow: { "configmaps" => ["list"], "widgets" => ["get"],
                                                           "deployments.apps" => ["get"] }))
      expect(call("request", { verb: "list", resource: "configmaps", api_version: "v1" }, ctx: core).last)
        .to include("kind: ConfigMapList")
      expect(call("request", { verb: "get", resource: "widgets", api_version: "v1", name: "w" }, ctx: core).last)
        .to eq("v1 has no resource widgets")
      expect(call("request", { verb: "get", resource: "deployments", name: "checkout", subresource: "scale" },
                  ctx: core).last).to include("kind: Scale", "replicas: 3")
    end

    it "runs allowlisted writes once per approval with the write credential, and only when the tool needs approval" do
      body = { "data" => { "LOG_LEVEL" => "debug" } }
      expect(call("request", { verb: "patch", resource: "configmaps", name: "checkout-config", body: body }).last)
        .to include("LOG_LEVEL: debug")
      expect(fake.writes.last.authorization).to eq("Bearer token-k8s-rw")
      excepted = context(plan: KubernetesService.plan(allow: allow_list, approved: []))
      expect(call("request", { verb: "patch", resource: "configmaps", name: "checkout-config", body: body },
                  ctx: excepted).last)
        .to eq("kubernetes.request: patch is a write and this agent excepts request from approval, so it may only " \
               "get and list")
      expect(call("request", { verb: "get", resource: "configmaps", name: "checkout-config" }, ctx: excepted).last)
        .to include("debug")
    end

    it "creates, updates and deletes inside the call's namespace only" do
      writable = context(plan: KubernetesService.plan(allow: { "configmaps" => ["*"] }, gated: false))
      new = { "metadata" => { "name" => "extra" }, "data" => { "a" => "1" } }
      expect(call("request", { verb: "create", resource: "configmaps", body: new }, ctx: writable).last)
        .to include("name: extra", "namespace: payments")
      update = { "metadata" => { "name" => "extra", "namespace" => "payments" }, "data" => { "a" => "2" } }
      expect(call("request", { verb: "update", resource: "configmaps", name: "extra", body: update },
                  ctx: context(call_id: "toolu_2", plan: writable.plan)).last).to include("a: '2'")
      expect(call("request", { verb: "patch", resource: "configmaps", name: "extra", patch_type: "json",
                               body: [{ "op" => "replace", "path" => "/data/a", "value" => "3" }] },
                  ctx: context(call_id: "toolu_3", plan: writable.plan)).last).to include("a: '3'")
      expect(call("request", { verb: "delete", resource: "configmaps", name: "extra" },
                  ctx: context(call_id: "toolu_4", plan: writable.plan)).last).to include("status: Success")
      elsewhere = { "metadata" => { "name" => "x", "namespace" => "ledger" } }
      expect(call("request", { verb: "create", resource: "configmaps", body: elsewhere },
                  ctx: context(call_id: "toolu_5", plan: writable.plan)).last)
        .to eq("kubernetes.request: the body names namespace ledger, the call runs in payments")
      expect(call("request", { verb: "patch", resource: "configmaps", name: "x", body: {}, patch_type: "yaml" },
                  ctx: context(call_id: "toolu_6", plan: writable.plan)).last).to include("patch_type")
    end
  end

  define_method(:pod_on) { |node, name, **options| FakeKubernetes.pod_on(node, name, **options) }
  define_method(:workloads) { FakeKubernetes.workloads }
end
