# typed: false
# frozen_string_literal: true

require "fleet/control/sandbox/manifests"
require "support/factories"

RSpec.describe Fleet::Control::Sandbox::Manifests do
  let(:config) do
    Fleet::Control::Config.new(strong_runtime_class: "kata-fc", kube_namespace: "sbx", sandbox_image: "base:1",
                               appa_runtime_image: "appa:0.38.0", service_account_prefix: "fleet-run-",
                               platform_egress: ["temporal-frontend.temporal.svc:7233"])
  end
  let(:sandbox) { Factories.sandbox_spec(egress: ["api.github.com:443", "10.0.0.0/8:5432", "1.2.3.4:443", "::1:8443"]) }
  let(:input) do
    Fleet::Contracts::SandboxStartInput.new(run_id: "Run_ABC!!", plan: Factories.run_plan(sandbox: sandbox),
                                            bundle_uri: "https://blobs/b.tgz", task_queue: "sandbox-Run_ABC!!",
                                            wallclock_seconds: 60)
  end
  let(:manifests) { described_class.new(config: config, input: input) }

  it "derives Kubernetes-safe names and run labels" do
    expect(manifests.pod_name).to eq("fleet-run-run-abc")
    expect(manifests.service_account_name).to eq("fleet-run-run-abc")
    expect(manifests.network_policy_name).to eq("fleet-run-run-abc-egress")
    expect(manifests.secret_name).to eq("fleet-run-run-abc-vault")
    expect(manifests.labels).to include("fleet.dev/run-id" => "Run_ABC!!", "fleet.dev/team" => "payments",
                                        "fleet.dev/agent" => "k8s-alert-triage")
  end

  it "renders the service account, network policy, and pod without the secret" do
    objects = manifests.render(env: { "FLEET_RUN_ID" => "Run_ABC!!" }, secret_keys: ["VAULT_TOKEN"])
    expect(objects.map { |h| h["kind"] }).to eq(%w[ServiceAccount NetworkPolicy Pod])
    expect(objects.to_s).not_to include("stringData")
  end

  describe "#pod" do
    let(:pod) { manifests.pod(env: { "B" => "2", "A" => "1" }, secret_keys: ["VAULT_TOKEN"]) }
    let(:spec) { pod["spec"] }
    let(:main) { spec["containers"].find { |c| c["name"] == "fleet-sandbox" } }
    let(:appa) { spec["containers"].find { |c| c["name"] == "appa-runtime" } }

    it "applies the strong runtime class and the hardened security contract" do
      expect(spec["runtimeClassName"]).to eq("kata-fc")
      expect(spec["serviceAccountName"]).to eq("fleet-run-run-abc")
      expect(spec["securityContext"]).to include("runAsNonRoot" => true,
                                                 "seccompProfile" => { "type" => "RuntimeDefault" })
      [main, appa, spec["initContainers"].first].each do |c|
        expect(c["securityContext"]).to include("readOnlyRootFilesystem" => true, "allowPrivilegeEscalation" => false,
                                                "capabilities" => { "drop" => ["ALL"] })
      end
    end

    it "mounts the bundle read-only and a sized tmpfs scratch at /tmp" do
      expect(spec["volumes"]).to eq([{ "name" => "bundle", "emptyDir" => {} },
                                     { "name" => "appa-state",
                                       "emptyDir" => { "medium" => "Memory", "sizeLimit" => "64Mi" } },
                                     { "name" => "scratch",
                                       "emptyDir" => { "medium" => "Memory", "sizeLimit" => "512Mi" } }])
      expect(main["volumeMounts"]).to include({ "name" => "bundle", "mountPath" => "/bundle", "readOnly" => true },
                                              { "name" => "scratch", "mountPath" => "/tmp" })
      expect(spec["initContainers"].first).to include("name" => "fetch-bundle", "image" => "base:1")
      expect(spec["initContainers"].first["env"]).to eq([{ "name" => "FLEET_BUNDLE_URI",
                                                           "value" => "https://blobs/b.tgz" }])
    end

    it "gives the main container sorted env plus the token from the per-run secret" do
      expect(main["image"]).to eq("base:1") # the platform base image, whatever the agent
      expect(main["env"]).to eq([{ "name" => "A", "value" => "1" }, { "name" => "B", "value" => "2" },
                                 { "name" => "VAULT_TOKEN",
                                   "valueFrom" => { "secretKeyRef" => { "name" => "fleet-run-run-abc-vault",
                                                                        "key" => "VAULT_TOKEN" } } }])
      expect(main["resources"]).to eq("requests" => { "cpu" => "1", "memory" => "2Gi" },
                                      "limits" => { "cpu" => "1", "memory" => "2Gi" })
    end

    it "omits the secret reference when there is no token" do
      names = manifests.pod(env: {}, secret_keys: [])["spec"]["containers"].first["env"].map { |h| h["name"] }
      expect(names).not_to include("VAULT_TOKEN")
    end

    it "serves the appa runtime for the kagent adapter on localhost with the bundle policy and its own state" do
      expect(appa["image"]).to eq("appa:0.38.0")
      expect(appa["args"]).to eq(["runtime", "--adapter", "kagent", "--config", "/bundle/appa.toml",
                                  "--db", "/var/lib/appa/appa.db", "--listen", "127.0.0.1:18787"])
      expect(appa["ports"]).to eq([{ "name" => "appa", "containerPort" => 18_787, "protocol" => "TCP" }])
      expect(appa["volumeMounts"]).to eq([{ "name" => "bundle", "mountPath" => "/bundle", "readOnly" => true },
                                          { "name" => "appa-state", "mountPath" => "/var/lib/appa" }])
      expect(appa).not_to have_key("env")
    end

    it "hands the sandbox worker the run's authority token for its relay, and the sidecar none" do
      containers = manifests.pod(env: {}, secret_keys: %w[VAULT_TOKEN FLEET_APPA_AUTHORITY_TOKEN])["spec"]["containers"]
      refs = %w[VAULT_TOKEN FLEET_APPA_AUTHORITY_TOKEN].map do |key|
        { "name" => key, "valueFrom" => { "secretKeyRef" => { "name" => "fleet-run-run-abc-vault", "key" => key } } }
      end
      expect(containers.first["env"]).to eq(refs)
      expect(containers.last).not_to have_key("env")
    end
  end

  describe "#runtime_class_name" do
    it "runs standard isolation on the cluster default" do
      standard = described_class.new(config: config, input: with_isolation("standard"))
      expect(standard.runtime_class_name).to be_nil
      expect(standard.pod(env: {}, secret_keys: [])["spec"]).not_to have_key("runtimeClassName")
    end

    it "refuses strong isolation when the cluster has no strong class" do
      none = described_class.new(config: Fleet::Control::Config.new, input: input)
      expect { none.runtime_class_name }.to raise_error(Fleet::Control::Sandbox::Error, /no strong RuntimeClass/)
    end

    it "rejects unknown isolation levels" do
      odd = described_class.new(config: config, input: with_isolation("vm"))
      expect { odd.runtime_class_name }.to raise_error(Fleet::Control::Sandbox::Error, /unknown sandbox isolation/)
    end

    define_method(:with_isolation) do |level|
      Fleet::Contracts::SandboxStartInput.from_hash(
        input.to_h.merge("plan" => input.plan.to_h.merge("sandbox" => sandbox.to_h.merge("isolation" => level)))
      )
    end
  end

  describe "#network_policy" do
    let(:policy) { manifests.network_policy }

    it "denies ingress, allows DNS, and maps egress entries to rules" do
      expect(policy["spec"]["podSelector"]).to eq("matchLabels" => { "fleet.dev/run-id" => "Run_ABC!!" })
      expect(policy["spec"]["ingress"]).to eq([])
      anywhere = [{ "ipBlock" => { "cidr" => "0.0.0.0/0", "except" => ["169.254.169.254/32"] } },
                  { "ipBlock" => { "cidr" => "::/0", "except" => ["fd00:ec2::254/128"] } }]
      expect(policy["spec"]["egress"]).to eq([
                                               { "ports" => [{ "protocol" => "UDP", "port" => 53 },
                                                             { "protocol" => "TCP", "port" => 53 }],
                                                 "to" => anywhere },
                                               { "ports" => [{ "protocol" => "TCP", "port" => 443 }],
                                                 "to" => anywhere },
                                               { "ports" => [{ "protocol" => "TCP", "port" => 5432 }],
                                                 "to" => [{ "ipBlock" => { "cidr" => "10.0.0.0/8" } }] },
                                               { "ports" => [{ "protocol" => "TCP", "port" => 443 }],
                                                 "to" => [{ "ipBlock" => { "cidr" => "1.2.3.4/32" } }] },
                                               { "ports" => [{ "protocol" => "TCP", "port" => 8443 }],
                                                 "to" => [{ "ipBlock" => { "cidr" => "::1/128" } }] },
                                               { "ports" => [{ "protocol" => "TCP", "port" => 7233 }],
                                                 "to" => anywhere }
                                             ])
      expect(policy["metadata"]["annotations"]["fleet.dev/egress-hosts"])
        .to eq("api.github.com:443,10.0.0.0/8:5432,1.2.3.4:443,::1:8443,temporal-frontend.temporal.svc:7233")
    end

    # A hostname entry would otherwise open its port to every destination, and the node's
    # metadata service hands out the node role. Rules are OR'ed, so every one must exclude it.
    it "lets no egress rule reach the instance metadata service" do
      wide = described_class.new(config: config, input: Fleet::Contracts::SandboxStartInput.from_hash(
        input.to_h.merge("plan" => input.plan.to_h.merge("sandbox" => sandbox.to_h.merge(
          "egress" => ["metadata.internal:80", "169.254.0.0/16:80", "0.0.0.0/0:80", "fd00:ec2::/64:80", "10.1.2.3:80"]
        )))
      ))
      metadata = [IPAddr.new("169.254.169.254"), IPAddr.new("fd00:ec2::254")]
      wide.network_policy["spec"]["egress"].each do |rule|
        expect(rule["to"]).not_to be_nil
        metadata.each do |address|
          reaching = rule["to"].select do |peer|
            block = peer["ipBlock"]
            IPAddr.new(block["cidr"]).include?(address) &&
              Array(block["except"]).none? { |cidr| IPAddr.new(cidr).include?(address) }
          end
          expect(reaching).to eq([]), "#{rule} reaches #{address}"
        end
      end
      excepts = wide.network_policy["spec"]["egress"].flat_map { |r| r["to"] }.filter_map { |p| p["ipBlock"]["except"] }
      expect(excepts.flatten.uniq).to contain_exactly("169.254.169.254/32", "fd00:ec2::254/128")

      %w[169.254.169.254:80 fd00:ec2::254:80].each do |entry|
        direct = described_class.new(config: config, input: Fleet::Contracts::SandboxStartInput.from_hash(
          input.to_h.merge("plan" => input.plan.to_h.merge("sandbox" => sandbox.to_h.merge("egress" => [entry])))
        ))
        expect { direct.network_policy }.to raise_error(Fleet::Control::Sandbox::Error, /instance metadata service/)
      end
    end

    it "rejects malformed egress entries" do
      bad = described_class.new(config: config, input: Fleet::Contracts::SandboxStartInput.from_hash(
        input.to_h.merge("plan" => input.plan.to_h.merge("sandbox" => sandbox.to_h.merge("egress" => ["nohost"])))
      ))
      expect { bad.network_policy }.to raise_error(Fleet::Control::Sandbox::Error, /must be host:port/)
    end
  end

  # Sandboxes get AWS access from Vault, never the platform's IRSA role (design §10): the
  # EKS webhook injects a role only for a service account annotated with one.
  it "gives the per-run service account no IRSA annotation and the pod no AWS identity" do
    account, _policy, pod = manifests.render(env: { "FLEET_RUN_ID" => "Run_ABC!!" },
                                             secret_keys: %w[VAULT_TOKEN FLEET_APPA_AUTHORITY_TOKEN])
    expect(account["metadata"].keys).to contain_exactly("name", "namespace", "labels")
    rendered = JSON.generate([account, pod])
    %w[eks.amazonaws.com AWS_ROLE_ARN AWS_WEB_IDENTITY_TOKEN_FILE AWS_CONTAINER_ aws-iam-token AWS_ACCESS_KEY_ID]
      .each { |marker| expect(rendered).not_to include(marker) }
  end

  it "renders the token secret separately" do
    secret = manifests.secret("VAULT_TOKEN" => "s.token", "APPA_FLEET_AUTHORITY_TOKEN" => "run.sig")
    expect(secret).to include("kind" => "Secret",
                              "stringData" => { "VAULT_TOKEN" => "s.token", "APPA_FLEET_AUTHORITY_TOKEN" => "run.sig" })
    expect(secret["metadata"]).to include("name" => "fleet-run-run-abc-vault", "namespace" => "sbx")
  end
end
