# typed: false
# frozen_string_literal: true

require "open3"
require "fleet/control/sandbox/kubectl"

RSpec.describe Fleet::Control::Sandbox::Kubectl do
  subject(:kubectl) { described_class.new(binary: "/opt/kubectl", context: "kind", namespace: "sbx") }

  let(:ok) { typed_double(Process::Status, success?: true) }
  let(:failed) { typed_double(Process::Status, success?: false) }
  let(:prefix) { ["/opt/kubectl", "--context", "kind", "--namespace", "sbx"] }

  it "applies manifests as one YAML stream on stdin" do
    allow(Open3).to receive(:capture2e).and_return(["ok", ok])
    kubectl.apply([{ "kind" => "Pod" }, { "kind" => "Secret" }])
    expect(Open3).to have_received(:capture2e).with(*prefix, "apply", "-f", "-",
                                                    stdin_data: "---\nkind: Pod\n---\nkind: Secret\n")
  end

  it "raises with kubectl's output when a command fails" do
    allow(Open3).to receive(:capture2e).and_return(["error: denied\n", failed])
    expect do
      kubectl.delete("pod", "p")
    end.to raise_error(Fleet::Control::Sandbox::Error, /kubectl delete failed: error: denied/)
  end

  it "waits for readiness and reports the result" do
    allow(Open3).to receive(:capture2e).with(*prefix, "wait", "--for=condition=Ready", "pod/p", "--timeout=15s")
                                       .and_return(["ok", ok], ["timed out", failed])
    expect(kubectl.ready?("p", timeout_seconds: 15)).to be(true)
    expect(kubectl.ready?("p", timeout_seconds: 15)).to be(false)
  end

  it "lists labelled objects as kubectl's JSON items" do
    allow(Open3).to receive(:capture2e).with(*prefix, "get", "pods,secrets", "-l", "a=b", "-o", "json")
                                       .and_return(['{"items":[{"kind":"Pod"}]}', ok], ['{"kind":"List"}', ok])
    expect(kubectl.list("pods,secrets", "a=b")).to eq([{ "kind" => "Pod" }])
    expect(kubectl.list("pods,secrets", "a=b")).to eq([])
  end

  it "reads the pod phase, Unknown when the pod is gone" do
    allow(Open3).to receive(:capture2e).with(*prefix, "get", "pod", "p", "-o", "jsonpath={.status.phase}")
                                       .and_return(["Running\n", ok], ["not found", failed])
    expect(kubectl.pod_phase("p")).to eq("Running")
    expect(kubectl.pod_phase("p")).to eq("Unknown")
  end

  it "deletes without waiting and ignores missing objects" do
    allow(Open3).to receive(:capture2e).and_return(["", ok])
    kubectl.delete("serviceaccount", "sa")
    expect(Open3).to have_received(:capture2e).with(*prefix, "delete", "serviceaccount", "sa", "--ignore-not-found",
                                                    "--wait=false")
  end

  it "omits --context when none is configured" do
    allow(Open3).to receive(:capture2e).and_return(["", ok])
    described_class.new.delete("pod", "p")
    expect(Open3).to have_received(:capture2e).with("kubectl", "--namespace", "fleet-sandboxes", "delete", "pod", "p",
                                                    "--ignore-not-found", "--wait=false")
  end
end
