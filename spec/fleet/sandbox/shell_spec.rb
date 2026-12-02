# typed: false
# frozen_string_literal: true

require "fleet/sandbox/shell"
require "support/sandbox_helpers"

RSpec.describe Fleet::Sandbox::Shell do
  include SandboxHelpers

  let(:policy) do
    Fleet::Contracts::CliPolicy.new(allow: ["^kubectl (get|describe|logs)", "^echo", "^cat", "^sleep", "^true",
                                            "^aws s3 ls", "^env"],
                                    require_approval: ["^kubectl rollout"], deny: ["^kubectl delete", "xargs"])
  end
  let(:shell) { described_class.new(policy: policy, scratch_dir: File.join(scratch, "shell")) }

  describe ".segments" do
    it "splits on every pipeline and list operator and keeps quoting" do
      expect(described_class.segments("kubectl get pods | grep 'a b' && echo x; cat y || true")).to eq(
        ["kubectl get pods", "grep 'a b'", "echo x", "cat y", "true"]
      )
      expect(described_class.segments(%(echo "a | b" |& wc; sleep 1 &))).to eq(['echo "a | b"', "wc", "sleep 1"])
      expect(described_class.segments("echo x 2>&1 >&2 && echo y >out")).to eq(["echo x 2>&1 >&2", "echo y >out"])
      expect(described_class.segments("")).to eq([])
      expect(described_class.segments("| |")).to eq([])
    end
  end

  describe ".evaluate" do
    it "applies deny, then require_approval, then allow, with default deny" do
      expect(described_class.evaluate("kubectl get pods", policy).action).to eq("allow")
      expect(described_class.evaluate("kubectl rollout undo deploy/x", policy).action).to eq("require_approval")
      expect(described_class.evaluate("kubectl delete pod x", policy).action).to eq("deny")
      expect(described_class.evaluate("rm -rf /", policy).action).to eq("deny")
      expect(described_class.evaluate("", policy).action).to eq("deny")
    end

    it "catches a denied or unlisted segment inside a pipeline" do
      verdict = described_class.evaluate("kubectl get pods | xargs kubectl delete", policy)
      expect(verdict.action).to eq("deny")
      expect(verdict.reason).to include("denied by \"xargs\"")
      expect(described_class.evaluate("kubectl get pods | jq .", policy).reason).to include("matches no allow pattern")
      approval = described_class.evaluate("echo hi && kubectl rollout restart deploy/x", policy)
      expect(approval.action).to eq("require_approval")
      expect(approval.reason).to include("requires approval")
      expect(described_class.evaluate("echo hi", policy).reason).to eq('allowed by "^echo"')
      expect(described_class::Verdict.new(action: "odd", segment: "x").reason).to eq('"x": odd')
    end
  end

  describe "#run" do
    it "captures output and runs in the scratch directory with a minimal environment" do
      run = shell.run("echo $HOME; env | grep -c VAULT || true", timeout: 5)
      expect(run.exit_code).to eq(0)
      expect(run.stdout).to eq("#{File.join(scratch, 'shell')}\n0\n")
      expect(run.timed_out).to be(false)
    end

    it "gives a command no credential, Vault token or mount bearer from the worker's environment" do
      secrets = { "VAULT_TOKEN" => "hvs.run", "FLEET_MCP_RUN_TOKEN" => "mount-bearer", "KUBECONFIG" => "/tmp/kube",
                  "AWS_ACCESS_KEY_ID" => "AKIAFAKE" }
      secrets.each { |k, v| ENV[k] = v }
      run = shell.run("env", timeout: 5)
      names = run.stdout.lines.map { |l| l.split("=", 2).first }
      expect(names).to include("PATH", "HOME", "TMPDIR", "LANG")
      expect(names & secrets.keys).to eq([])
      expect(run.stdout).not_to include(*secrets.values)
      expect(shell.env.keys).to eq(%w[PATH HOME TMPDIR LANG])
    ensure
      secrets&.each_key { |k| ENV.delete(k) }
    end

    context "with an isolated network" do
      let(:isolated) do
        described_class.new(policy: policy, scratch_dir: File.join(scratch, "shell"), network: "isolated")
      end
      let(:ok) { Fleet::Sandbox::Subprocess::Result.new(stdout: "hi\n", stderr: "", exit_code: 0) }

      it "runs each command in a network namespace of its own, after checking once that it can" do
        argvs = []
        allow(Fleet::Sandbox::Subprocess).to receive(:run) { |argv, _options| (argvs << argv) && ok }
        expect(isolated.run("echo hi", timeout: 5).stdout).to eq("hi\n")
        isolated.run("echo again", timeout: 5)
        expect(argvs).to eq([%w[unshare --net --map-root-user /bin/true],
                             ["unshare", "--net", "--map-root-user", "/bin/sh", "-c", "echo hi"],
                             ["unshare", "--net", "--map-root-user", "/bin/sh", "-c", "echo again"]])
        expect(isolated.argv("x")).to eq(["unshare", "--net", "--map-root-user", "/bin/sh", "-c", "x"])
        expect(shell.argv("x")).to eq(["/bin/sh", "-c", "x"])
      end

      it "refuses to run when the sandbox cannot create a network namespace" do
        denied = Fleet::Sandbox::Subprocess::Result.new(stdout: "", stderr: "unshare: Operation not permitted\n",
                                                        exit_code: 1)
        allow(Fleet::Sandbox::Subprocess).to receive(:run).and_return(denied)
        expect { isolated.run("echo hi", timeout: 5) }
          .to raise_error(described_class::Error,
                          /cannot give the shell a network namespace of its own \(unshare: Operation not permitted\)/)
        missing = described_class.new(policy: policy, scratch_dir: File.join(scratch, "shell"), network: "isolated")
        allow(Fleet::Sandbox::Subprocess).to receive(:run).and_raise(Errno::ENOENT, "unshare")
        expect { missing.run("echo hi", timeout: 5) }.to raise_error(described_class::Error, /No such file/)
      end

      it "takes only isolated or host" do
        expect { described_class.new(policy: policy, network: "none") }.to raise_error(ArgumentError, /isolated, host/)
      end
    end

    it "reports timeouts" do
      run = shell.run("sleep 5", timeout: 0.2)
      expect(run.timed_out).to be(true)
      expect(run.exit_code).to be_nil
    end
  end
end
