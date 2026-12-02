# typed: false
# frozen_string_literal: true

require "json"
require "open3"
require "fleet/cli"

RSpec.describe Fleet::CLI::Doctor::Analysis do
  let(:classes_json) { JSON.parse(File.read(File.join(__dir__, "fixtures", "runtimeclasses.json"))) }
  let(:nodes_json) { JSON.parse(File.read(File.join(__dir__, "fixtures", "nodes.json"))) }
  let(:ok) { instance_double(Process::Status, success?: true) }
  let(:fail_status) { instance_double(Process::Status, success?: false) }

  describe ".parse_runtime_classes" do
    it "classifies runtime class handlers" do
      by_name = described_class.parse_runtime_classes(classes_json).to_h { |c| [c.name, c] }
      expect(by_name["gvisor"].family).to eq(:gvisor)
      expect(by_name["gvisor"].strong).to be(true)
      expect(by_name["kata-fc"].hypervisor).to eq("firecracker")
      expect(by_name["kata-qemu"].hypervisor).to eq("qemu")
      expect(by_name["crun"].strong).to be(false)
    end

    it "handles an empty list" do
      expect(described_class.parse_runtime_classes({})).to eq([])
    end
  end

  describe ".classify_handler" do
    it "recognises every known family and hypervisor" do
      expect(described_class.classify_handler("runsc", "x")).to eq([:gvisor, nil])
      expect(described_class.classify_handler("x", "gvisor")).to eq([:gvisor, nil])
      expect(described_class.classify_handler("kata-fc", "k")).to eq([:kata, "firecracker"])
      expect(described_class.classify_handler("kata", "kata-firecracker")).to eq([:kata, "firecracker"])
      expect(described_class.classify_handler("kata-clh", "k")).to eq([:kata, "cloud-hypervisor"])
      expect(described_class.classify_handler("kata",
                                              "kata-cloud-hypervisor")).to eq([:kata, "cloud-hypervisor"])
      expect(described_class.classify_handler("kata-qemu", "k")).to eq([:kata, "qemu"])
      expect(described_class.classify_handler("kata-dragonball", "k")).to eq([:kata, "dragonball"])
      expect(described_class.classify_handler("kata", "kata")).to eq([:kata, nil])
      expect(described_class.classify_handler("runc", "r")).to eq([:runc, nil])
      expect(described_class.classify_handler("crun", "c")).to eq([:runc, nil])
      expect(described_class.classify_handler("youki", "y")).to eq([:unknown, nil])
    end
  end

  describe ".parse_nodes" do
    it "parses node info" do
      nodes = described_class.parse_nodes(nodes_json)
      expect(nodes.first.container_runtime).to start_with("containerd")
      expect(nodes.first.arch).to eq("arm64")
    end

    it "tolerates nodes with no nodeInfo" do
      nodes = described_class.parse_nodes({ "items" => [{ "metadata" => { "name" => "n" },
                                                          "status" => {} }] })
      expect(nodes.first.kernel).to eq("")
    end
  end

  describe ".suggest_mapping" do
    let(:classes) { described_class.parse_runtime_classes(classes_json) }

    it "prefers kata+firecracker for strong, then kata, then gvisor" do
      expect(described_class.suggest_mapping(classes, {})["strong"]["runtimeClassName"]).to eq("kata-fc")
      expect(described_class.suggest_mapping(classes, { "kata-fc" => false })["strong"]["runtimeClassName"])
        .to eq("kata-qemu")
      expect(described_class.suggest_mapping(classes,
                                             { "kata-fc" => false,
                                               "kata-qemu" => false })["strong"]["runtimeClassName"])
        .to eq("gvisor")
    end

    it "reports no strong class when none is usable" do
      only_runc = described_class.parse_runtime_classes({ "items" => [{ "metadata" => { "name" => "runc" },
                                                                        "handler" => "runc" }] })
      mapping = described_class.suggest_mapping(only_runc, {})
      expect(mapping).not_to have_key("strong")
      expect(mapping["note"]).to include("refused")
    end
  end

  describe ".probe_pod_manifest" do
    it "builds a probe pod with the sandbox security contract" do
      pod = described_class.probe_pod_manifest("p", "gvisor")
      c = pod["spec"]["containers"].first
      expect(pod["spec"]["runtimeClassName"]).to eq("gvisor")
      expect(c["securityContext"]["readOnlyRootFilesystem"]).to be(true)
      expect(c["securityContext"]["capabilities"]["drop"]).to eq(["ALL"])
      expect(pod["spec"]["volumes"].first["emptyDir"]["medium"]).to eq("Memory")
    end
  end
end

RSpec.describe Fleet::CLI::Doctor do
  let(:classes_json) { JSON.parse(File.read(File.join(__dir__, "fixtures", "runtimeclasses.json"))) }
  let(:nodes_json) { JSON.parse(File.read(File.join(__dir__, "fixtures", "nodes.json"))) }
  let(:ok) { instance_double(Process::Status, success?: true) }
  let(:fail_status) { instance_double(Process::Status, success?: false) }

  describe "#local_ok?" do
    it "prints ok for every tool when commands succeed and match" do
      allow(Open3).to receive(:capture2e).and_return(["ruby 3.4.12 gitVersion\n", ok])
      expect { expect(described_class.new.local_ok?).to be(true) }.to output(/ruby\s+ok/).to_stdout
    end

    it "prints MISS and returns false when a command fails or does not match" do
      allow(Open3).to receive(:capture2e).and_return(["ruby 2.6.10\n", ok], ["", fail_status])
      expect { expect(described_class.new.local_ok?).to be(false) }.to output(/MISS/).to_stdout
    end
  end

  describe "#cluster_ok?" do
    subject(:doctor) { described_class.new }

    it "skips when there is no current context" do
      allow(Open3).to receive(:capture2e).with("kubectl", "config",
                                               "current-context").and_return(["", fail_status])
      expect { expect(doctor.cluster_ok?).to be(true) }.to output(/no current kube context/).to_stdout
    end

    it "lists nodes and runtime classes and suggests a mapping" do
      allow(Open3).to receive(:capture2e).with("kubectl", "config",
                                               "current-context").and_return(["kind\n", ok])
      allow(Open3).to receive(:capture2).with("kubectl", "get", "nodes", "-o",
                                              "json").and_return([nodes_json.to_json, ok])
      allow(Open3).to receive(:capture2).with("kubectl", "get", "runtimeclasses", "-o", "json")
                                        .and_return([classes_json.to_json, ok])
      expect { expect(doctor.cluster_ok?).to be(true) }
        .to output(/node-a.*\n.*runtime classes.*\n.*gvisor.*STRONG.*\n.*kata-fc.*STRONG \(firecracker\)[\s\S]*runtimeClassName: kata-fc/) # rubocop:disable Layout/LineLength
        .to_stdout
    end

    it "explains when no runtime classes exist" do
      allow(Open3).to receive(:capture2e).with("kubectl", "config",
                                               "current-context").and_return(["kind\n", ok])
      allow(Open3).to receive(:capture2).with("kubectl", "get", "nodes", "-o", "json").and_return(["{}", ok])
      allow(Open3).to receive(:capture2).with("kubectl", "get", "runtimeclasses", "-o",
                                              "json").and_return(["{}", ok])
      expect { doctor.cluster_ok? }.to output(/\(none\) -> only hardened runc/).to_stdout
    end

    it "raises when kubectl fails" do
      allow(Open3).to receive(:capture2e).with("kubectl", "config",
                                               "current-context").and_return(["kind\n", ok])
      allow(Open3).to receive(:capture2).with("kubectl", "get", "nodes", "-o",
                                              "json").and_return(["", fail_status])
      expect { doctor.cluster_ok? }.to raise_error(/kubectl get nodes/)
    end

    define_method(:stub_probe_cluster) do
      allow(Open3).to receive(:capture2e).and_return(["x\n", ok])
      allow(Open3).to receive(:capture2e).with("kubectl", "config",
                                               "current-context").and_return(["kind\n", ok])
      allow(Open3).to receive(:capture2).with("kubectl", "get", "nodes", "-o", "json").and_return(["{}", ok])
      allow(Open3).to receive(:capture2).with("kubectl", "get", "runtimeclasses", "-o", "json")
                                        .and_return([classes_json.to_json, ok])
    end

    it "probes each class when --probe is given" do
      doctor.run(["--probe", "--skip-cluster"]) # sets @probe without hitting a cluster
      stub_probe_cluster
      allow(Open3).to receive(:capture2e).with("kubectl", "apply", "-f", "-", stdin_data: kind_of(String))
                                         .and_return(["created",
                                                      ok], ["error", fail_status], ["created", ok],
                                                     ["created", ok])
      allow(Open3).to receive(:capture2e).with("kubectl", "wait", anything, anything, "--timeout=60s")
                                         .and_return(["ok", ok], ["timeout", fail_status], ["ok", ok])
      expect do
        doctor.cluster_ok?
      end.to output(/gvisor\s+ran ok[\s\S]*kata-fc\s+FAILED[\s\S]*kata-qemu\s+FAILED[\s\S]*crun\s+ran ok/)
        .to_stdout
    end
  end

  describe "#run" do
    it "returns 0 when local checks pass with --skip-cluster" do
      allow(Open3).to receive(:capture2e).and_return(["ruby 3.4.12 gitVersion\n", ok])
      expect do
        expect(described_class.new.run(["--skip-cluster"])).to eq(0)
      end.to output(/Local toolchain/).to_stdout
    end

    it "returns 1 when a check fails and runs cluster checks with a custom kubectl" do
      allow(Open3).to receive(:capture2e).and_return(["", fail_status])
      expect do
        expect(described_class.new.run(["--kubectl",
                                        "/opt/k"])).to eq(1)
      end.to output(/no current kube context/).to_stdout
    end
  end
end

RSpec.describe Fleet::CLI do
  it "dispatches to the doctor command" do
    allow(Open3).to receive(:capture2e).and_return(["ruby 3.4.12 gitVersion\n",
                                                    instance_double(Process::Status, success?: true)])
    expect do
      expect(described_class.run(%w[doctor --skip-cluster])).to eq(0)
    end.to output(/Local toolchain/).to_stdout
  end

  it "prints usage for unknown commands" do
    expect { expect(described_class.run(["nope"])).to eq(2) }.to output(/usage: fleet/).to_stderr
    expect { expect(described_class.run([])).to eq(2) }.to output(/usage/).to_stderr
  end
end
