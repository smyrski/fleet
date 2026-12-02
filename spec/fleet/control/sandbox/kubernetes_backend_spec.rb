# typed: false
# frozen_string_literal: true

require "fleet/control/sandbox/kubernetes_backend"
require "support/factories"

RSpec.describe Fleet::Control::Sandbox::KubernetesBackend do
  subject(:backend) { described_class.new(config: config, kubectl: kubectl) }

  let(:config) { Fleet::Control::Config.new(strong_runtime_class: "gvisor", ready_timeout_seconds: 20) }
  let(:kubectl) { typed_double(Fleet::Control::Sandbox::Kubectl, namespace: "fleet-sandboxes", apply: nil, delete: nil) }
  let(:input) do
    Fleet::Contracts::SandboxStartInput.new(run_id: "run_1", plan: Factories.run_plan, bundle_uri: "https://b/x.tgz",
                                            task_queue: "sandbox-run_1", wallclock_seconds: 60)
  end

  define_method(:request) do |secret_env = {}|
    Fleet::Control::Sandbox::StartRequest.new(input: input, env: { "FLEET_RUN_ID" => "run_1" }, secret_env: secret_env)
  end

  it "builds its own kubectl from the config by default" do
    expect(described_class.new(config: config).mode).to eq("kubernetes")
  end

  describe "#recorded and #delete" do
    it "lists the sandbox objects by run label and deletes one by kind and name" do
      items = [
        { "kind" => "Pod", "metadata" => { "name" => "fleet-run-r1", "creationTimestamp" => "2026-11-09T10:00:00Z",
                                           "labels" => { "fleet.dev/run-id" => "r1" } } },
        { "kind" => "NetworkPolicy", "metadata" => { "name" => "fleet-run-r1-egress",
                                                     "labels" => { "fleet.dev/run-id" => "r1" } } },
        { "kind" => "Secret", "metadata" => { "name" => "unlabelled" } },
        { "kind" => "Secret" }
      ]
      allow(kubectl).to receive(:list).with("pods,secrets,networkpolicies,serviceaccounts",
                                            "app.kubernetes.io/name=fleet-sandbox").and_return(items)
      recorded = backend.recorded
      expect(recorded.map(&:to_h)).to eq(
        [{ "run_id" => "r1", "kind" => "Pod", "name" => "fleet-run-r1", "created_at" => "2026-11-09T10:00:00Z" },
         { "run_id" => "r1", "kind" => "NetworkPolicy", "name" => "fleet-run-r1-egress" }]
      )
      backend.delete(recorded.last)
      expect(kubectl).to have_received(:delete).with("networkpolicy", "fleet-run-r1-egress")
    end
  end

  describe "#start" do
    it "applies the secret first, then the objects, and returns the pod id once Ready" do
      allow(kubectl).to receive(:ready?).and_return(true)
      id = backend.start(request("VAULT_TOKEN" => "s.x", "FLEET_APPA_AUTHORITY_TOKEN" => "run_1.sig")) do
        raise "no heartbeat when ready at once"
      end
      expect(id).to eq("k8s:fleet-sandboxes/fleet-run-run-1")
      expect(kubectl).to have_received(:apply) do |objects|
        expect(objects.map { |o| o["kind"] }).to eq(%w[Secret ServiceAccount NetworkPolicy Pod])
        expect(objects.first["stringData"]).to eq("VAULT_TOKEN" => "s.x", "FLEET_APPA_AUTHORITY_TOKEN" => "run_1.sig")
        worker = objects.last["spec"]["containers"].first
        expect(worker["env"].map { |e| e["name"] }.last(2)).to eq(%w[VAULT_TOKEN FLEET_APPA_AUTHORITY_TOKEN])
        expect(objects.last["spec"]["containers"].last).not_to have_key("env")
      end
      expect(kubectl).to have_received(:ready?).with("fleet-run-run-1", timeout_seconds: 15)
    end

    it "applies no secret when there is no token and heartbeats between wait slices" do
      allow(kubectl).to receive(:ready?).and_return(false, true)
      allow(kubectl).to receive(:pod_phase).and_return("Pending")
      beats = 0
      backend.start(request) { beats += 1 }
      expect(beats).to eq(1)
      expect(kubectl).to have_received(:apply) { |objects|
        expect(objects.map { |h| h["kind"] }).not_to include("Secret")
      }
      expect(kubectl).to have_received(:ready?).with("fleet-run-run-1", timeout_seconds: 5)
    end

    it "fails fast when the pod terminates" do
      allow(kubectl).to receive_messages(ready?: false, pod_phase: "Failed")
      expect { backend.start(request) { nil } }.to raise_error(Fleet::Control::Sandbox::Error, /entered phase Failed/)
    end

    it "gives up after the readiness timeout" do
      allow(kubectl).to receive_messages(ready?: false, pod_phase: "Pending")
      expect { backend.start(request) { nil } }.to raise_error(Fleet::Control::Sandbox::Error, /not Ready after 20s/)
    end
  end

  describe "#stop" do
    it "deletes the pod, secret, network policy, and service account" do
      backend.stop(run_id: "run_1", sandbox_id: "k8s:fleet-sandboxes/fleet-run-run-1")
      expect(kubectl).to have_received(:delete).with("pod", "fleet-run-run-1")
      expect(kubectl).to have_received(:delete).with("secret", "fleet-run-run-1-vault")
      expect(kubectl).to have_received(:delete).with("networkpolicy", "fleet-run-run-1-egress")
      expect(kubectl).to have_received(:delete).with("serviceaccount", "fleet-run-run-1")
    end
  end
end
