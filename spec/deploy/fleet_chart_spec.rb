# typed: false
# frozen_string_literal: true

require "open3"
require "yaml"
require "support/helm_chart"
require "fleet/version"
require "fleet/control/sandbox/kubernetes_backend"

# deploy/charts/fleet rendered with `helm template`: what reaches the cluster with the default
# values (deploy/platform/values.yaml) and with a production values file. Skipped without helm.
RSpec.describe "deploy/charts/fleet" do
  before { skip "helm is not installed" unless HelmChart.available? }

  let(:default) { HelmChart.default }
  let(:production) { HelmChart.production }
  let(:chart_values) { YAML.safe_load_file(File.join(HelmChart::CHART, "values.yaml")) }
  let(:components) { %w[web brain control] }

  describe "lint" do
    it "passes helm lint --strict with the default and the production values" do
      [[HelmChart::PLATFORM_VALUES], [HelmChart::PLATFORM_VALUES, HelmChart::PRODUCTION_VALUES]].each do |files|
        out, status = HelmChart.lint(*files)
        expect(status).to be_success, out
        expect(out).to include("0 chart(s) failed")
      end
    end

    it "has the platform's version as appVersion" do
      chart = YAML.safe_load_file(File.join(HelmChart::CHART, "Chart.yaml"))
      expect(chart["appVersion"]).to eq(Fleet::VERSION)
      expect(default.container("web")["image"]).to eq("ghcr.io/fleet/platform:#{Fleet::VERSION}")
    end
  end

  describe "platform values" do
    # Helm may drop null leaves; the readers treat a missing key and null alike.
    let(:compact) do
      lambda do |value|
        value.is_a?(Hash) ? value.compact.transform_values { |v| compact.call(v) } : value
      end
    end

    let(:platform_file) { YAML.safe_load_file(HelmChart::PLATFORM_VALUES) }

    it "keeps the chart's platform defaults equal to deploy/platform/values.yaml" do
      expect(chart_values.slice(*platform_file.keys)).to eq(platform_file)
    end

    it "renders deploy/platform/values.yaml into the file the gateway and control read" do
      file = YAML.safe_load(default.find("ConfigMap", "fleet-platform").dig("data", "values.yaml"))
      expect(compact.call(file)).to eq(compact.call(platform_file))
      %w[web control].each do |component|
        expect(default.env_config(component)["FLEET_PLATFORM_VALUES"]).to eq("/etc/fleet/platform/values.yaml")
        mount = default.container(component)["volumeMounts"].find { |m| m["name"] == "platform-values" }
        expect(mount).to include("mountPath" => "/etc/fleet/platform", "readOnly" => true)
      end
      expect(default.container("brain")["volumeMounts"].map { |m| m["name"] }).not_to include("platform-values")
    end

    it "carries a cluster's overrides (teams, RuntimeClass, platformEgress) into that file" do
      file = YAML.safe_load(production.find("ConfigMap", "fleet-platform").dig("data", "values.yaml"))
      expect(file.dig("teams", "payments", "cost_center")).to eq("CC-4100")
      expect(file["teams_default"]).to eq("daily_usd" => 100)
      expect(file.dig("sandbox", "runtimeClasses", "strong", "runtimeClassName")).to eq("gvisor")
      expect(file.dig("sandbox", "platformEgress")).to include("fleet-web.fleet.svc.cluster.local:80")
    end

    it "rolls the pods when the platform values change" do
      changed = HelmChart.render(HelmChart::PLATFORM_VALUES,
                                 values: { "teams" => { "search" => { "daily_usd" => 5 } } })
      checksum = ->(release, c) { release.deployment(c).dig("spec", "template", "metadata", "annotations") }
      expect(checksum.call(changed, "control")["checksum/platform"])
        .not_to eq(checksum.call(default, "control")["checksum/platform"])
      expect(checksum.call(default, "brain")).not_to have_key("checksum/platform")
    end

    it "refuses a release namespace other than serviceAccounts.namespace" do
      expect { HelmChart.render(HelmChart::PLATFORM_VALUES, namespace: "default") }
        .to raise_error(HelmChart::RenderError, /install into serviceAccounts.namespace \("fleet"\)/)
    end

    it "refuses a sandbox namespace equal to the platform namespace" do
      expect { HelmChart.render(HelmChart::PLATFORM_VALUES, values: { "sandbox" => { "namespace" => "fleet" } }) }
        .to raise_error(HelmChart::RenderError, /sandbox.namespace \("fleet"\) must differ/)
    end
  end

  describe "security contexts" do
    it "runs every workload non-root with a read-only root, no capabilities, RuntimeDefault seccomp" do
      [default, production].each do |release|
        expect(release.pod_specs.size).to eq(4) # web, brain, control, migrations
        release.pod_specs.each do |pod|
          expect(pod["securityContext"]).to include("runAsNonRoot" => true, "runAsUser" => 1000,
                                                    "seccompProfile" => { "type" => "RuntimeDefault" })
          expect(pod["enableServiceLinks"]).to be(false)
          pod["containers"].each do |container|
            expect(container["securityContext"]).to eq(
              "allowPrivilegeEscalation" => false, "readOnlyRootFilesystem" => true, "runAsNonRoot" => true,
              "capabilities" => { "drop" => ["ALL"] }, "seccompProfile" => { "type" => "RuntimeDefault" }
            )
            expect(container["volumeMounts"]).to include("name" => "tmp", "mountPath" => "/tmp")
          end
          expect(pod["volumes"].find { |v| v["name"] == "tmp" }.dig("emptyDir", "medium")).to eq("Memory")
        end
      end
    end

    it "refuses values that weaken the container hardening" do
      expect do
        HelmChart.render(HelmChart::PLATFORM_VALUES,
                         values: { "containerSecurityContext" => { "readOnlyRootFilesystem" => false } })
      end.to raise_error(HelmChart::RenderError, /readOnlyRootFilesystem/)
      expect do
        HelmChart.render(HelmChart::PLATFORM_VALUES, values: { "podSecurityContext" => { "runAsNonRoot" => false } })
      end.to raise_error(HelmChart::RenderError, /runAsNonRoot/)
    end

    it "mounts a Kubernetes API token only into control" do
      expect(default.pod_specs.to_h { |p| [p["serviceAccountName"], p["automountServiceAccountToken"]] })
        .to eq("fleet-gateway" => false, "fleet-brain" => false, "fleet-control" => true, "fleet-migrations" => false)
      default.of_kind("ServiceAccount").each do |sa|
        expect(sa["automountServiceAccountToken"]).to be(sa.dig("metadata", "name") == "fleet-control")
      end
    end
  end

  describe "RBAC" do
    # What each public Kubectl method runs, as (resource, verb) pairs: kubectl's client-side
    # apply reads then creates or patches, `wait` lists and watches the named pod, `delete`
    # reads then deletes (--ignore-not-found).
    let(:kinds) { Fleet::Control::Sandbox::KubernetesBackend::KINDS.split(",") }
    let(:calls) do
      { apply: [kinds, %w[get create patch]], list: [kinds, %w[list]], delete: [kinds, %w[get delete]],
        ready?: [%w[pods], %w[get list watch]], pod_phase: [%w[pods], %w[get]] }
    end
    let(:required) do
      calls.values.flat_map { |resources, verbs| resources.product(verbs) }.uniq
    end

    let(:granted) { ->(role) { role["rules"].flat_map { |r| r["resources"].product(r["verbs"]) } } }

    it "maps every kubectl call control makes" do
      expect(Fleet::Control::Sandbox::Kubectl.public_instance_methods(false) - [:namespace])
        .to match_array(calls.keys), "a new kubectl call needs its RBAC verbs mapped here and in templates/rbac.yaml"
    end

    it "grants control exactly the verbs its kubectl calls need, in the sandbox namespace only" do
      roles = default.of_kind("Role")
      expect(roles.size).to eq(1)
      role = roles.first
      expect(role.dig("metadata", "namespace")).to eq("fleet-sandboxes")
      expect(granted.call(role)).to match_array(required)
      expect(role["rules"].find { |r| r["resources"] == ["networkpolicies"] }["apiGroups"]).to eq(["networking.k8s.io"])
      expect(role["rules"].flat_map { |r| r["resources"] }).not_to include("pods/log", "pods/exec", "pods/attach")
      expect(default.of_kind("ClusterRole") + default.of_kind("ClusterRoleBinding")).to be_empty
    end

    it "binds the role to the control service account alone" do
      binding = default.find("RoleBinding", "fleet-control-sandboxes")
      expect(binding.dig("metadata", "namespace")).to eq("fleet-sandboxes")
      expect(binding["subjects"]).to eq([{ "kind" => "ServiceAccount", "name" => "fleet-control",
                                           "namespace" => "fleet" }])
      expect(binding["roleRef"]).to include("kind" => "Role", "name" => "fleet-control-sandboxes")
      expect(default.of_kind("RoleBinding").size).to eq(1)
    end

    it "creates the sandbox namespace (kept on uninstall, restricted) with a default-deny policy" do
      namespace = default.find("Namespace", "fleet-sandboxes")
      expect(namespace.dig("metadata", "annotations", "helm.sh/resource-policy")).to eq("keep")
      expect(namespace.dig("metadata", "labels", "pod-security.kubernetes.io/enforce")).to eq("restricted")
      policy = default.find("NetworkPolicy", "fleet-sandbox-default-deny")
      expect(policy.dig("metadata", "namespace")).to eq("fleet-sandboxes")
      expect(policy["spec"]).to eq("podSelector" => {}, "policyTypes" => %w[Ingress Egress])
    end

    it "leaves the namespace, policy and role out when disabled" do
      release = HelmChart.render(HelmChart::PLATFORM_VALUES,
                                 values: { "rbac" => { "create" => false },
                                           "sandboxNamespace" => { "create" => false,
                                                                   "defaultDenyNetworkPolicy" => false } })
      expect(release.of_kind("Namespace") + release.of_kind("NetworkPolicy") + release.of_kind("Role")).to be_empty
    end
  end

  describe "service accounts and IRSA" do
    it "names and annotates the accounts from serviceAccounts" do
      accounts = production.of_kind("ServiceAccount").to_h do |sa|
        [sa.dig("metadata", "name"), sa.dig("metadata", "annotations")]
      end
      arn = "arn:aws:iam::111122223333:role"
      expect(accounts["fleet-brain"]).to include("eks.amazonaws.com/role-arn" => "#{arn}/fleet-brain")
      expect(accounts["fleet-control"]).to eq("eks.amazonaws.com/role-arn" => "#{arn}/fleet-control")
      expect(accounts["fleet-gateway"]).to be_nil
      expect(production.deployment("brain").dig("spec", "template", "spec", "serviceAccountName")).to eq("fleet-brain")
    end
  end

  describe "secrets" do
    let(:secret_names) { chart_values.dig("secrets", "env").keys }

    it "creates no Secret and puts no secret variable in a ConfigMap" do
      [default, production].each do |release|
        expect(release.of_kind("Secret")).to be_empty
        components.each { |c| expect(release.env_config(c).keys & secret_names).to be_empty }
      end
    end

    it "references every secret from an existing Secret, required only for DATABASE_URL and SECRET_KEY_BASE" do
      refs = components.to_h { |c| [c, default.secret_refs(default.container(c))] }
      refs["migrations"] = default.secret_refs(default.migration_job.dig("spec", "template", "spec", "containers", 0))
      chart_values.dig("secrets", "env").each do |name, entry|
        entry["components"].each do |component|
          expect(refs[component][name]).to eq("name" => "fleet-platform", "key" => name,
                                              "optional" => !%w[DATABASE_URL SECRET_KEY_BASE].include?(name))
        end
        (components + ["migrations"] - entry["components"]).each { |c| expect(refs[c]).not_to have_key(name) }
      end
    end

    it "takes a secret's Secret name and key from its entry" do
      refs = production.secret_refs(production.container("control"))
      expect(refs["DATABASE_URL"]).to eq("name" => "fleet-registry-pg", "key" => "uri", "optional" => false)
      expect(refs["VAULT_TOKEN"]).to eq("name" => "fleet-vault-token", "key" => "token", "optional" => true)
      expect(refs["FLEET_SIEM_TOKEN"]).to eq("name" => "fleet-platform", "key" => "FLEET_SIEM_TOKEN",
                                             "optional" => true)
    end

    it "accepts more secret variables in the same shape, and drops one with no components" do
      release = HelmChart.render(HelmChart::PLATFORM_VALUES, values: { "secrets" => { "env" => {
                                   "AWS_ACCESS_KEY_ID" => { "components" => ["brain"], "secretName" => "static" },
                                   "OPENAI_API_KEY" => { "components" => [] }
                                 } } })
      refs = release.secret_refs(release.container("brain"))
      expect(refs["AWS_ACCESS_KEY_ID"]).to eq("name" => "static", "key" => "AWS_ACCESS_KEY_ID", "optional" => true)
      expect(refs).not_to have_key("OPENAI_API_KEY")
    end

    it "refuses a secret given as a plain value" do
      %w[DATABASE_URL VAULT_TOKEN SLACK_SIGNING_SECRET AWS_SECRET_ACCESS_KEY].each do |name|
        expect { HelmChart.render(HelmChart::PLATFORM_VALUES, values: { "env" => { "control" => { name => "x" } } }) }
          .to raise_error(HelmChart::RenderError, /env.control.#{name} is a secret/)
      end
      expect { HelmChart.render(HelmChart::PLATFORM_VALUES, values: { "migrations" => { "env" => { "DATABASE_URL" => "x" } } }) }
        .to raise_error(HelmChart::RenderError, /migrations.env.DATABASE_URL is a secret/)
      expect do
        HelmChart.render(HelmChart::PLATFORM_VALUES,
                         values: { "secrets" => { "env" => { "VAULT_TOKEN" => { "value" => "s" } } } })
      end.to raise_error(HelmChart::RenderError, /value/)
    end
  end

  describe "environment" do
    let(:variables) { HelmChart.readme_variables }
    let(:secret_names) { chart_values.dig("secrets", "env").keys }

    it "classifies every variable deploy/platform/README.md lists for a process" do
      expect(variables.size).to be > 80
      unclassified = variables.keys - secret_names - HelmChart::INJECTED - HelmChart::CHART_SET.keys -
                     chart_values["env"].values.flat_map(&:keys)
      expect(unclassified).to be_empty, "add these to values.yaml env (or secrets.env): #{unclassified}"
    end

    it "lists every settable variable under the component that reads it in values.yaml" do
      variables.each do |name, readers|
        next if secret_names.include?(name) || HelmChart::INJECTED.include?(name) || HelmChart::CHART_SET.key?(name)

        listed = readers.flat_map { |r| r == "shared" ? ["shared"] : [r, "shared"] }
        expect(listed.any? { |scope| chart_values.dig("env", scope)&.key?(name) }).to be(true),
                                                                                      "#{name} (#{readers})"
      end
    end

    it "renders each settable variable into the ConfigMap of every component that reads it" do
      settable = variables.reject { |n, _| secret_names.include?(n) || HelmChart::INJECTED.include?(n) }
      overrides = Hash.new { |h, k| h[k] = {} }
      settable.each { |name, readers| readers.each { |r| overrides[r][name] = "set-#{name.downcase}" } }
      release = HelmChart.render(HelmChart::PLATFORM_VALUES, values: { "env" => overrides })
      settable.each do |name, readers|
        targets = readers.include?("shared") ? components : readers
        targets.each { |c| expect(release.env_config(c)[name]).to eq("set-#{name.downcase}"), "#{c}: #{name}" }
      end
    end

    it "sets the chart-owned variables from structured values" do
      HelmChart::CHART_SET.each do |name, readers|
        readers.each { |c| expect(production.env_config(c)).to have_key(name) }
      end
      expect(default.env_config("brain")["FLEET_BOOT_FILE"]).to eq("/app/config/environment.rb")
      expect(default.env_config("control")["FLEET_GATEWAY_URL"]).to eq("http://fleet-web.fleet.svc.cluster.local:80")
      expect(default.env_config("web")["PORT"]).to eq("3000")
      expect(default.env_config("brain")["FLEET_MODEL_REGISTRY_PATH"]).to start_with("/tmp/")
      expect(default.env_config("control")["KUBECACHEDIR"]).to start_with("/tmp/")
      components.each do |c|
        expect(default.env_config(c)).to include("RAILS_ENV" => "production", "LOG_LEVEL" => "info")
        expect(default.env_config(c)).not_to have_key("OTEL_EXPORTER_OTLP_ENDPOINT")
        expect(production.env_config(c)).to include(
          "TEMPORAL_ADDRESS" => "temporal-frontend.temporal.svc.cluster.local:7233",
          "TEMPORAL_NAMESPACE" => "fleet-prod",
          "OTEL_EXPORTER_OTLP_ENDPOINT" => "http://otel-collector.observability.svc.cluster.local:4318"
        )
        expect(default.container(c)["envFrom"]).to eq([{ "configMapRef" => { "name" => "fleet-#{c}-env" } }])
      end
    end

    it "lets a component's env win over shared and unset a variable with null" do
      release = HelmChart.render(HelmChart::PLATFORM_VALUES,
                                 values: { "env" => { "shared" => { "LOG_LEVEL" => "debug" },
                                                      "control" => { "LOG_LEVEL" => "warn",
                                                                     "RAILS_LOG_LEVEL" => nil } } })
      expect(release.env_config("brain")["LOG_LEVEL"]).to eq("debug")
      expect(release.env_config("control")["LOG_LEVEL"]).to eq("warn")
      expect(release.env_config("control")).not_to have_key("RAILS_LOG_LEVEL")
    end

    it "points SIEM and chargeback exporters at the control worker only" do
      expect(production.env_config("control")).to include("FLEET_SIEM_URL" => a_string_starting_with("https://"),
                                                          "FLEET_CHARGEBACK_FORMAT" => "csv")
      %w[web brain].each { |c| expect(production.env_config(c).keys.grep(/SIEM|CHARGEBACK/)).to be_empty }
      %w[FLEET_SIEM_TOKEN FLEET_CHARGEBACK_TOKEN].each do |name|
        expect(production.secret_refs(production.container("control"))).to have_key(name)
      end
    end
  end

  describe "Temporal mTLS" do
    it "mounts the client certificate Secret read-only and points the TLS variables at it" do
      components.each do |c|
        expect(production.container(c)["volumeMounts"])
          .to include("name" => "temporal-tls", "mountPath" => "/etc/fleet/temporal-tls", "readOnly" => true)
        volume = production.deployment(c).dig("spec", "template", "spec", "volumes").find do |v|
          v["name"] == "temporal-tls"
        end
        expect(volume["secret"]).to include("secretName" => "fleet-worker-client")
        expect(production.env_config(c)).to include(
          "TEMPORAL_TLS_CERT" => "/etc/fleet/temporal-tls/tls.crt",
          "TEMPORAL_TLS_KEY" => "/etc/fleet/temporal-tls/tls.key",
          "TEMPORAL_TLS_CA" => "/etc/fleet/temporal-tls/ca.crt",
          "TEMPORAL_TLS_SERVER_NAME" => "temporal-frontend.temporal.svc.cluster.local"
        )
        expect(default.env_config(c).keys.grep(/TEMPORAL_TLS/)).to be_empty
      end
    end
  end

  describe "workloads" do
    it "selects each role by args on the one platform image, pinned by digest in production" do
      expect(components.to_h { |c| [c, default.container(c)["args"]] }).to eq(
        "web" => %w[bin/rails server -b 0.0.0.0 -p
                    3000], "brain" => %w[bin/fleet-brain], "control" => %w[bin/fleet-control]
      )
      components.each do |c|
        expect(default.container(c)).not_to have_key("command")
        expect(production.container(c)["image"]).to match(%r{\Aghcr.io/fleet/platform@sha256:[0-9a-f]{64}\z})
      end
    end

    it "probes every role on /healthz: web on the port Rails binds, the workers on FLEET_HEALTH_PORT" do
      web = default.container("web")
      port = web["args"][web["args"].index("-p") + 1].to_i
      expect(web["ports"]).to eq([{ "name" => "http", "containerPort" => port, "protocol" => "TCP" }])
      %w[startupProbe livenessProbe readinessProbe].each do |probe|
        expect(web[probe]["httpGet"]).to eq("path" => "/healthz", "port" => "http")
        %w[brain control].each do |c|
          expect(default.container(c)[probe]["httpGet"]).to eq("path" => "/healthz", "port" => "health")
        end
      end
      %w[brain control].each do |c|
        expect(default.container(c)["ports"]).to eq([{ "name" => "health", "containerPort" => 8081,
                                                       "protocol" => "TCP" }])
        expect(default.env_config(c)["FLEET_HEALTH_PORT"]).to eq("8081")
      end
      service = default.find("Service", "fleet-web")
      expect(service["spec"]["ports"]).to eq([{ "name" => "http", "port" => 80, "targetPort" => "http",
                                                "protocol" => "TCP" }])
    end

    it "replaces or removes a probe given as values" do
      probe = { "exec" => { "command" => ["/bin/sh", "-c", "test -f /tmp/healthy"] }, "periodSeconds" => 30 }
      brain = { "livenessProbe" => probe.merge("httpGet" => nil), "startupProbe" => nil }
      release = HelmChart.render(HelmChart::PLATFORM_VALUES, values: { "components" => { "brain" => brain } })
      expect(release.container("brain")["livenessProbe"]).to include(probe)
      expect(release.container("brain")["livenessProbe"]).not_to have_key("httpGet")
      expect(release.container("brain")).not_to have_key("startupProbe")
    end

    it "sizes each role's /tmp, larger for control" do
      workloads = %w[web brain control].map { |c| default.deployment(c) } + [default.migration_job]
      sizes = workloads.map do |w|
        w.dig("spec", "template", "spec", "volumes").find { |v| v["name"] == "tmp" }.dig("emptyDir", "sizeLimit")
      end
      expect(sizes).to eq(%w[256Mi 256Mi 512Mi 256Mi])
    end

    it "runs several replicas behind a PodDisruptionBudget, spread over zones and nodes" do
      components.each do |c|
        spec = production.deployment(c).dig("spec", "template", "spec")
        expect(spec["topologySpreadConstraints"].map { |t| t["topologyKey"] })
          .to eq(%w[topology.kubernetes.io/zone kubernetes.io/hostname])
        expect(spec["topologySpreadConstraints"].first["labelSelector"]["matchLabels"])
          .to include("app.kubernetes.io/component" => c)
        pdb = production.find("PodDisruptionBudget", "fleet-#{c}")
        expect(pdb["spec"]).to include("maxUnavailable" => 1)
        expect(production.deployment(c)["spec"]["replicas"]).to be >= 2
      end
    end

    it "routes the production Ingress to the web Service" do
      ingress = production.find("Ingress", "fleet-web")
      expect(ingress.dig("spec", "ingressClassName")).to eq("nginx")
      backend = ingress.dig("spec", "rules", 0, "http", "paths", 0, "backend", "service")
      expect(backend).to eq("name" => "fleet-web", "port" => { "name" => "http" })
      expect(default.of_kind("Ingress")).to be_empty
    end
  end

  describe "migrations" do
    let(:job) { default.migration_job }

    it "runs bin/rails db:migrate as a pre-install and pre-upgrade hook with the platform image" do
      expect(job.dig("metadata", "annotations")).to include("helm.sh/hook" => "pre-install,pre-upgrade",
                                                            "helm.sh/hook-weight" => "0")
      pod = job.dig("spec", "template", "spec")
      container = pod["containers"].first
      expect(container["args"]).to eq(%w[bin/rails db:migrate])
      expect(container["image"]).to eq(default.container("web")["image"])
      expect(pod).to include("restartPolicy" => "Never", "serviceAccountName" => "fleet-migrations")
      expect(container["env"].first).to eq("name" => "RAILS_ENV", "value" => "production")
      expect(container).not_to have_key("envFrom") # hooks run before the release's ConfigMaps exist
      sa = default.find("ServiceAccount", "fleet-migrations")
      expect(sa.dig("metadata", "annotations", "helm.sh/hook-weight").to_i).to be < 0
    end

    it "can be turned off" do
      release = HelmChart.render(HelmChart::PLATFORM_VALUES, values: { "migrations" => { "enabled" => false } })
      expect(release.of_kind("Job")).to be_empty
    end
  end
end
