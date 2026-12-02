# typed: false
# frozen_string_literal: true

# A test fake whose second half is seed data (realistic API objects, kept one per block).
# rubocop:disable Layout/LineLength, Metrics/ClassLength, Metrics/MethodLength, Metrics/AbcSize
# rubocop:disable Naming/MethodParameterName
require "json"
require "rack"
require "securerandom"
require "time"

# A small in-memory Kubernetes API for the kubernetes tool service's specs: the unit specs
# reach it through WebMock (`stub_request(:any, /k8s.test/).to_rack(app)`), the e2e stack
# serves it over WEBrick (spec/e2e/support/tool_services.rb). It answers the calls the
# service makes, with realistic objects:
#
# - GET of objects and collections (namespaced and across namespaces), labelSelector
#   (equality, `in`), fieldSelector (equality and !=, dotted paths), limit;
# - discovery (/api/v1, /apis/<group>/<version>) and metrics.k8s.io when `metrics` is on;
# - PATCH as merge, strategic (merge with `$patch: replace`) and JSON patch (test, add,
#   replace); the scale subresource; a Deployment template change rolls out like the
#   controller: the ReplicaSet with that template becomes the newest revision;
# - POST (create, and pods/<name>/eviction, refused with 429 while `blocked` holds the pod),
#   PUT, DELETE with a uid precondition (409 when it fails).
#
# Every request is recorded with its verb, path, query, Authorization and body. With
# `tokens` set, any other bearer gets 401.
class FakeKubernetes
  Request = Struct.new(:verb, :path, :query, :authorization, :body, :content_type, keyword_init: true)

  CORE = %w[pods services configmaps secrets events namespaces nodes endpoints serviceaccounts].freeze
  CLUSTER = %w[namespaces nodes].freeze
  GROUPS = { "apps/v1" => %w[deployments replicasets statefulsets daemonsets controllerrevisions],
             "policy/v1" => %w[poddisruptionbudgets],
             "autoscaling/v2" => %w[horizontalpodautoscalers],
             "monitoring.coreos.com/v1" => %w[servicemonitors] }.freeze
  KINDS = { "pods" => "Pod", "services" => "Service", "configmaps" => "ConfigMap", "secrets" => "Secret",
            "events" => "Event", "namespaces" => "Namespace", "nodes" => "Node", "endpoints" => "Endpoints",
            "serviceaccounts" => "ServiceAccount", "deployments" => "Deployment", "replicasets" => "ReplicaSet",
            "statefulsets" => "StatefulSet", "daemonsets" => "DaemonSet",
            "controllerrevisions" => "ControllerRevision", "poddisruptionbudgets" => "PodDisruptionBudget",
            "horizontalpodautoscalers" => "HorizontalPodAutoscaler", "servicemonitors" => "ServiceMonitor" }.freeze
  PATH = %r{\A/(?:api/v1|apis/(?<group>[^/]+/[^/]+))(?:/namespaces/(?<ns>[^/]+))?/(?<plural>[a-z]+)(?:/(?<name>[^/]+))?(?:/(?<sub>[a-z]+))?\z}

  attr_accessor :tokens, :metrics
  attr_reader :blocked, :objects

  def initialize(objects = FakeKubernetes.payments, tokens: nil, metrics: true)
    @mutex = Mutex.new
    @objects = objects.map { |o| JSON.parse(JSON.generate(o)) }
    @requests = []
    @tokens = tokens
    @metrics = metrics
    @blocked = Hash.new(0) # "ns/name" => evictions to refuse
    @version = 1000
  end

  def requests = @mutex.synchronize { @requests.dup }
  def writes = requests.reject { |r| r.verb == "GET" }

  def find(plural, namespace, name)
    @mutex.synchronize { lookup(plural, namespace, name) }
  end

  def call(env)
    request = Rack::Request.new(env)
    body = request.body&.read.to_s
    @mutex.synchronize do
      @requests << Request.new(verb: request.request_method, path: request.path_info,
                               query: Rack::Utils.parse_query(request.query_string),
                               authorization: env["HTTP_AUTHORIZATION"], body: body, content_type: env["CONTENT_TYPE"])
      next status(401, "Unauthorized", "invalid bearer token") if @tokens && !@tokens.include?(bearer(env))

      route(request, body)
    end
  end

  # ---- routing

  def route(request, body)
    path = request.path_info
    return discovery(path) if path == "/api/v1" || (path.start_with?("/apis/") && path.count("/") == 3)
    return metrics_answer(path, request) if path.start_with?("/apis/metrics.k8s.io/")

    match = PATH.match(path) or return status(404, "NotFound", "the server could not find the requested resource")
    verb = request.request_method
    send(:"#{verb.downcase}_answer", match, request, body)
  end

  def get_answer(match, request, _body)
    plural, ns, name, sub = match.values_at(:plural, :ns, :name, :sub)
    return list(plural, ns, request) if name.nil?

    object = lookup(plural, ns, name) or return not_found(plural, name)
    return json(200, scale_of(object)) if sub == "scale"

    json(200, object)
  end

  def patch_answer(match, request, body)
    plural, ns, name, sub = match.values_at(:plural, :ns, :name, :sub)
    object = lookup(plural, ns, name) or return not_found(plural, name)
    patch = JSON.parse(body)
    if sub == "scale"
      object["spec"]["replicas"] = patch.dig("spec", "replicas")
      return json(200, scale_of(object))
    end
    before = JSON.generate(object["spec"]&.dig("template"))
    case request.content_type.to_s
    when /json-patch/
      failed = json_patch(object, patch)
      return status(422, "Invalid", failed) if failed
    else merge(object, patch)
    end
    rolled(object) if plural == "deployments" && JSON.generate(object.dig("spec", "template")) != before
    bump(object)
    json(200, object)
  end

  def post_answer(match, _request, body)
    plural, ns, name, sub = match.values_at(:plural, :ns, :name, :sub)
    return evict(ns, name) if sub == "eviction"

    object = JSON.parse(body)
    object["metadata"] ||= {}
    object["metadata"]["namespace"] = ns if ns
    object["metadata"]["uid"] ||= SecureRandom.uuid
    object["kind"] ||= KINDS[plural]
    return status(409, "AlreadyExists", "#{plural} #{object.dig('metadata', 'name')} already exists") if
      lookup(plural, ns, object.dig("metadata", "name"))

    @objects << bump(object)
    json(201, object)
  end

  def put_answer(match, _request, body)
    plural, ns, name = match.values_at(:plural, :ns, :name)
    object = lookup(plural, ns, name) or return not_found(plural, name)
    object.replace(JSON.parse(body).merge("kind" => object["kind"]))
    json(200, bump(object))
  end

  def delete_answer(match, _request, body)
    plural, ns, name = match.values_at(:plural, :ns, :name)
    object = lookup(plural, ns, name) or return not_found(plural, name)
    uid = body.empty? ? nil : JSON.parse(body).dig("preconditions", "uid")
    if uid && uid != object.dig("metadata", "uid")
      return status(409, "Conflict", "Precondition failed: UID in precondition: #{uid}, UID in object meta: " \
                                     "#{object.dig('metadata', 'uid')}")
    end
    @objects.delete(object)
    json(200, { "kind" => "Status", "status" => "Success" })
  end

  # ---- behaviour

  def evict(ns, name)
    pod = lookup("pods", ns, name) or return not_found("pods", name)
    key = "#{ns}/#{name}"
    if @blocked[key].positive?
      @blocked[key] -= 1
      return status(429, "TooManyRequests", "Cannot evict pod as it would violate the pod's disruption budget.")
    end
    @objects.delete(pod)
    json(201, { "kind" => "Status", "status" => "Success" })
  end

  # The Deployment controller, briefly: the ReplicaSet whose template matches becomes the
  # newest revision, and the Deployment records it.
  def rolled(deployment)
    uid = deployment.dig("metadata", "uid")
    sets = @objects.select { |o| o["kind"] == "ReplicaSet" && owned?(o, uid) }
    template = deployment.dig("spec", "template")
    target = sets.find do |rs|
      t = JSON.parse(JSON.generate(rs.dig("spec", "template")))
      t.dig("metadata", "labels")&.delete("pod-template-hash")
      t == template
    end
    return if target.nil?

    revision = sets.map { |rs| rs.dig("metadata", "annotations", "deployment.kubernetes.io/revision").to_i }.max + 1
    target["metadata"]["annotations"]["deployment.kubernetes.io/revision"] = revision.to_s
    deployment["metadata"]["annotations"]["deployment.kubernetes.io/revision"] = revision.to_s
  end

  def json_patch(object, ops)
    ops.each do |op|
      keys = op["path"].split("/").drop(1)
      parent = keys[0..-2].reduce(object) { |o, k| o[k] }
      case op["op"]
      when "test" then return "test failed for #{op['path']}" unless parent[keys.last] == op["value"]
      else parent[keys.last] = op["value"]
      end
    end
    nil
  end

  def merge(target, patch)
    patch.each do |key, value|
      if value.nil?
        target.delete(key)
      elsif value.is_a?(Hash) && value["$patch"] == "replace"
        target[key] = value.except("$patch")
      elsif value.is_a?(Hash) && target[key].is_a?(Hash)
        merge(target[key], value)
      else
        target[key] = value
      end
    end
  end

  # ---- reading

  def list(plural, ns, request)
    items = @objects.select { |o| o["kind"] == KINDS[plural] && (ns.nil? || o.dig("metadata", "namespace") == ns) }
    items = items.select do |o|
      labels?(o, request.params["labelSelector"]) && fields?(o, request.params["fieldSelector"])
    end
    limit = request.params["limit"].to_i
    more = limit.positive? && items.size > limit
    items = items.first(limit) if more
    json(200, { "kind" => "#{KINDS[plural]}List", "apiVersion" => "v1",
                "metadata" => more ? { "continue" => "next" } : {}, "items" => items })
  end

  def labels?(object, selector)
    return true if selector.to_s.empty?

    labels = object.dig("metadata", "labels") || {}
    selector.scan(/[^,(]+(?:\([^)]*\))?/).all? do |term|
      term = term.strip
      if (m = term.match(/\A(\S+) in \(([^)]*)\)\z/)) then m[2].split(",").include?(labels[m[1]])
      elsif term.include?("=") then labels[term.split("=", 2)[0]] == term.split("=", 2)[1]
      else labels.key?(term)
      end
    end
  end

  def fields?(object, selector)
    return true if selector.to_s.empty?

    selector.split(",").all? do |term|
      negate = term.include?("!=")
      key, value = term.split(negate ? "!=" : "=", 2)
      actual = key.split(".").reduce(object) { |o, k| o.is_a?(Hash) ? o[k] : nil }.to_s
      negate ? actual != value : actual == value
    end
  end

  def discovery(path)
    version = path == "/api/v1" ? "v1" : path.delete_prefix("/apis/")
    plurals = version == "v1" ? CORE : GROUPS[version]
    return status(404, "NotFound", "no group #{version}") if plurals.nil?

    json(200, { "kind" => "APIResourceList", "groupVersion" => version,
                "resources" => plurals.map do |p|
                  { "name" => p, "singularName" => p.delete_suffix("s"), "kind" => KINDS[p],
                    "namespaced" => !CLUSTER.include?(p) }
                end + [{ "name" => "pods/log", "kind" => "Pod", "namespaced" => true }] })
  end

  def metrics_answer(path, request)
    return status(404, "NotFound", "the server could not find the requested resource") unless @metrics

    items = if path.end_with?("/nodes") || path.include?("/nodes/")
              [{ "metadata" => { "name" => "node-a" }, "usage" => { "cpu" => "1250000000n", "memory" => "6291456Ki" } }]
            else
              @objects.select { |o| o["kind"] == "Pod" && labels?(o, request.params["labelSelector"]) }.map do |pod|
                { "metadata" => { "name" => pod.dig("metadata", "name") },
                  "containers" => [{ "name" => "app", "usage" => { "cpu" => "250m", "memory" => "512Mi" } }] }
              end
            end
    name = path[%r{/(?:pods|nodes)/([^/]+)\z}, 1]
    return json(200, items.find { |i| i.dig("metadata", "name") == name } || items.first) if name

    json(200, { "kind" => "PodMetricsList", "items" => items })
  end

  def lookup(plural, ns, name)
    @objects.find do |o|
      o["kind"] == KINDS[plural] && o.dig("metadata", "name") == name &&
        (CLUSTER.include?(plural) || o.dig("metadata", "namespace") == ns)
    end
  end

  def scale_of(object)
    { "kind" => "Scale", "apiVersion" => "autoscaling/v1", "metadata" => object["metadata"].slice("name", "namespace"),
      "spec" => { "replicas" => object.dig("spec", "replicas") }, "status" => { "replicas" => object.dig("spec", "replicas") } }
  end

  def owned?(object, uid) = Array(object.dig("metadata", "ownerReferences")).any? { |r| r["uid"] == uid }

  def bump(object)
    @version += 1
    object["metadata"]["resourceVersion"] = @version.to_s
    object
  end

  def bearer(env) = env["HTTP_AUTHORIZATION"].to_s.delete_prefix("Bearer ")
  def json(code, body) = [code, { "content-type" => "application/json" }, [JSON.generate(body)]]
  def not_found(plural, name) = status(404, "NotFound", "#{plural} \"#{name}\" not found")

  def status(code, reason, message)
    json(code, { "kind" => "Status", "apiVersion" => "v1", "status" => "Failure", "message" => message,
                 "reason" => reason, "code" => code })
  end

  # ---- extra objects specs add

  # A running pod on `node`, controlled by `owner` (a kind) or by nothing; unowned pods
  # without annotations live in `ledger`, the rest in `payments`.
  def self.pod_on(node, name, owner:, annotations: nil)
    { "kind" => "Pod", "metadata" => { "name" => name, "namespace" => owner.nil? && annotations.nil? ? "ledger" : "payments",
                                       "uid" => "uid-#{name}", "annotations" => annotations,
                                       "ownerReferences" => owner ? [{ "kind" => owner, "name" => "o", "controller" => true }] : nil }.compact,
      "spec" => { "nodeName" => node }, "status" => { "phase" => "Running" } }
  end

  # StatefulSet db (revisions 1 and 2, rolling to 2) and DaemonSet agent (revision 1), with
  # their ControllerRevisions.
  def self.workloads
    revision = lambda do |owner, uid, number, image|
      { "kind" => "ControllerRevision", "revision" => number,
        "metadata" => { "name" => "#{owner}-#{number}", "namespace" => "payments", "labels" => { "app" => owner },
                        "ownerReferences" => [{ "uid" => uid, "controller" => true }] },
        "data" => { "spec" => { "template" => { "$patch" => "replace", "metadata" => { "labels" => { "app" => owner } },
                                                "spec" => { "containers" => [{ "name" => owner, "image" => image }] } } } } }
    end
    template = ->(app, image) { { "metadata" => { "labels" => { "app" => app } }, "spec" => { "containers" => [{ "name" => app, "image" => image }] } } }
    [{ "kind" => "StatefulSet", "metadata" => { "name" => "db", "namespace" => "payments", "uid" => "uid-db" },
       "spec" => { "replicas" => 2, "selector" => { "matchLabels" => { "app" => "db" } }, "template" => template.call("db", "db:2") },
       "status" => { "readyReplicas" => 1, "updatedReplicas" => 1, "currentRevision" => "db-1", "updateRevision" => "db-2" } },
     revision.call("db", "uid-db", 1, "db:1"), revision.call("db", "uid-db", 2, "db:2"),
     { "kind" => "DaemonSet", "metadata" => { "name" => "agent", "namespace" => "payments", "uid" => "uid-agent" },
       "spec" => { "selector" => { "matchLabels" => { "app" => "agent" } }, "template" => template.call("agent", "agent:1") },
       "status" => { "desiredNumberScheduled" => 2, "updatedNumberScheduled" => 1, "numberAvailable" => 1 } },
     revision.call("agent", "uid-agent", 1, "agent:1")]
  end

  # ---- the payments scenario

  NOW = Time.utc(2026, 10, 31, 14, 20, 0)

  def self.payments
    template = lambda do |image|
      { "metadata" => { "labels" => { "app" => "checkout" } },
        "spec" => { "containers" => [{ "name" => "checkout", "image" => image,
                                       "resources" => { "requests" => { "cpu" => "500m", "memory" => "1Gi" },
                                                        "limits" => { "memory" => "2Gi" } } }] } }
    end
    deploy_uid = "uid-deploy-checkout"
    rs = lambda do |name, revision, image, replicas|
      t = template.call(image)
      t["metadata"]["labels"]["pod-template-hash"] = name.split("-").last
      { "kind" => "ReplicaSet", "apiVersion" => "apps/v1",
        "metadata" => { "name" => name, "namespace" => "payments", "uid" => "uid-#{name}",
                        "labels" => { "app" => "checkout", "pod-template-hash" => name.split("-").last },
                        "annotations" => { "deployment.kubernetes.io/revision" => revision.to_s,
                                           "kubernetes.io/change-cause" => "deploy #{image.split(':').last}" },
                        "ownerReferences" => [{ "kind" => "Deployment", "name" => "checkout", "uid" => deploy_uid,
                                                "controller" => true }],
                        "creationTimestamp" => "2026-10-29T10:00:00Z" },
        "spec" => { "replicas" => replicas, "selector" => { "matchLabels" => { "app" => "checkout" } }, "template" => t },
        "status" => { "replicas" => replicas, "readyReplicas" => replicas } }
    end
    pod = lambda do |name, node, state, ready, restarts, last = nil|
      { "kind" => "Pod", "apiVersion" => "v1",
        "metadata" => { "name" => name, "namespace" => "payments", "uid" => "uid-#{name}",
                        "labels" => { "app" => "checkout", "pod-template-hash" => "7d9f8c6b5" },
                        "creationTimestamp" => "2026-10-29T10:00:00Z",
                        "ownerReferences" => [{ "kind" => "ReplicaSet", "name" => "checkout-7d9f8c6b5",
                                                "uid" => "uid-checkout-7d9f8c6b5", "controller" => true }],
                        "managedFields" => [{ "manager" => "kubelet" }] },
        "spec" => { "nodeName" => node, "containers" => template.call("registry.internal/payments/checkout:v2.14.0")
                                                                .dig("spec", "containers"),
                    "volumes" => [{ "name" => "tmp", "emptyDir" => {} }] },
        "status" => { "phase" => "Running",
                      "conditions" => [{ "type" => "Ready", "status" => ready ? "True" : "False",
                                         "reason" => ready ? nil : "ContainersNotReady" }.compact],
                      "containerStatuses" => [{ "name" => "checkout", "ready" => ready, "restartCount" => restarts,
                                                "state" => state, "lastState" => last }.compact] } }
    end
    oom = { "terminated" => { "reason" => "OOMKilled", "exitCode" => 137, "finishedAt" => "2026-10-31T13:56:03Z" } }
    crash = { "waiting" => { "reason" => "CrashLoopBackOff",
                             "message" => "back-off 5m0s restarting failed container=checkout" } }
    running = { "running" => { "startedAt" => "2026-10-29T10:00:05Z" } }
    [
      { "kind" => "Namespace", "metadata" => { "name" => "payments" } },
      { "kind" => "Node", "apiVersion" => "v1",
        "metadata" => { "name" => "node-a", "labels" => { "node-role.kubernetes.io/worker" => "" },
                        "creationTimestamp" => "2026-10-01T00:00:00Z" },
        "spec" => {},
        "status" => { "conditions" => [{ "type" => "Ready", "status" => "True", "reason" => "KubeletReady" },
                                       { "type" => "MemoryPressure", "status" => "False" }],
                      "allocatable" => { "cpu" => "3920m", "memory" => "15Gi", "pods" => "110" },
                      "nodeInfo" => { "kubeletVersion" => "v1.31.2" } } },
      { "kind" => "Node", "apiVersion" => "v1",
        "metadata" => { "name" => "node-b", "creationTimestamp" => "2026-10-01T00:00:00Z" },
        "spec" => { "taints" => [{ "key" => "dedicated", "value" => "payments", "effect" => "NoSchedule" }] },
        "status" => { "conditions" => [{ "type" => "Ready", "status" => "True" },
                                       { "type" => "MemoryPressure", "status" => "True",
                                         "reason" => "KubeletHasInsufficientMemory" }],
                      "allocatable" => { "cpu" => "4", "memory" => "16Gi", "pods" => "110" },
                      "nodeInfo" => { "kubeletVersion" => "v1.31.2" } } },
      { "kind" => "Deployment", "apiVersion" => "apps/v1",
        "metadata" => { "name" => "checkout", "namespace" => "payments", "uid" => deploy_uid, "generation" => 4,
                        "resourceVersion" => "900", "creationTimestamp" => "2026-09-01T00:00:00Z",
                        "labels" => { "app" => "checkout" },
                        "annotations" => { "deployment.kubernetes.io/revision" => "3",
                                           "kubectl.kubernetes.io/last-applied-configuration" => "{\"huge\":true}" } },
        "spec" => { "replicas" => 3, "selector" => { "matchLabels" => { "app" => "checkout" } },
                    "template" => template.call("registry.internal/payments/checkout:v2.14.0") },
        "status" => { "observedGeneration" => 4, "replicas" => 3, "updatedReplicas" => 3, "readyReplicas" => 2,
                      "availableReplicas" => 2, "unavailableReplicas" => 1,
                      "conditions" => [{ "type" => "Available", "status" => "True", "reason" => "MinimumReplicasAvailable" },
                                       { "type" => "Progressing", "status" => "True",
                                         "reason" => "NewReplicaSetAvailable" }] } },
      rs.call("checkout-5c8d7b4f2", 2, "registry.internal/payments/checkout:v2.13.2", 0),
      rs.call("checkout-7d9f8c6b5", 3, "registry.internal/payments/checkout:v2.14.0", 3),
      pod.call("checkout-7d9f8c6b5-p9r2m", "node-a", running, true, 0),
      pod.call("checkout-7d9f8c6b5-x2k4q", "node-b", crash, false, 7, oom),
      pod.call("checkout-7d9f8c6b5-z8w1n", "node-a", running, true, 0),
      { "kind" => "Event", "metadata" => { "name" => "checkout-x2k4q.1", "namespace" => "payments" },
        "type" => "Warning", "reason" => "BackOff", "count" => 31, "lastTimestamp" => "2026-10-31T14:15:00Z",
        "involvedObject" => { "kind" => "Pod", "name" => "checkout-7d9f8c6b5-x2k4q", "uid" => "uid-checkout-7d9f8c6b5-x2k4q" },
        "message" => "Back-off restarting failed container checkout in pod checkout-7d9f8c6b5-x2k4q" },
      { "kind" => "Event", "metadata" => { "name" => "checkout-x2k4q.2", "namespace" => "payments" },
        "type" => "Normal", "reason" => "Pulled", "count" => 1, "lastTimestamp" => "2026-10-31T14:10:00Z",
        "involvedObject" => { "kind" => "Pod", "name" => "checkout-7d9f8c6b5-x2k4q", "uid" => "uid-checkout-7d9f8c6b5-x2k4q" },
        "message" => "Container image already present on machine" },
      { "kind" => "Event", "metadata" => { "name" => "old.1", "namespace" => "payments" },
        "type" => "Warning", "reason" => "FailedMount", "count" => 1, "lastTimestamp" => "2026-10-30T09:00:00Z",
        "involvedObject" => { "kind" => "Pod", "name" => "gone" }, "message" => "an old warning" },
      { "kind" => "Secret", "apiVersion" => "v1", "type" => "Opaque",
        "metadata" => { "name" => "checkout-db", "namespace" => "payments", "creationTimestamp" => "2026-09-01T00:00:00Z" },
        "data" => { "password" => "c3VwZXItc2VjcmV0LXBhc3N3b3Jk" } },
      { "kind" => "ConfigMap", "apiVersion" => "v1",
        "metadata" => { "name" => "checkout-config", "namespace" => "payments", "creationTimestamp" => "2026-09-01T00:00:00Z" },
        "data" => { "LOG_LEVEL" => "info" } },
      { "kind" => "Pod", "apiVersion" => "v1",
        "metadata" => { "name" => "ledger-0", "namespace" => "ledger", "uid" => "uid-ledger-0",
                        "creationTimestamp" => "2026-10-01T00:00:00Z",
                        "ownerReferences" => [{ "kind" => "StatefulSet", "name" => "ledger", "controller" => true }] },
        "spec" => { "nodeName" => "node-a", "containers" => [{ "name" => "ledger", "image" => "ledger:1" }] },
        "status" => { "phase" => "Running" } }
    ]
  end
end
# rubocop:enable Layout/LineLength, Metrics/ClassLength, Metrics/MethodLength, Metrics/AbcSize
# rubocop:enable Naming/MethodParameterName
