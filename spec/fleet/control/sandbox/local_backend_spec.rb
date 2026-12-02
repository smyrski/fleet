# typed: false
# frozen_string_literal: true

require "tmpdir"
require "minitar"
require "zlib"
require "fleet/control/sandbox/local_backend"
require "support/factories"

RSpec.describe Fleet::Control::Sandbox::LocalBackend do
  let(:backend) { described_class.new(root: root, sandbox_bin: "/opt/fleet-sandbox", ready_timeout: 5) }

  let(:root) { Dir.mktmpdir("fleet-local-backend") }
  let(:bundle_src) do
    dir = File.join(root, "src-bundle")
    FileUtils.mkdir_p(File.join(dir, "skills"))
    File.write(File.join(dir, "manifest.json"), "{}")
    File.write(File.join(dir, "skills", "a.md"), "skill")
    dir
  end
  let(:input) do
    Fleet::Contracts::SandboxStartInput.new(run_id: "run/1", plan: Factories.run_plan,
                                            bundle_uri: "file://#{bundle_src}", task_queue: "sandbox-run_1",
                                            wallclock_seconds: 60)
  end
  let(:request) do
    Fleet::Control::Sandbox::StartRequest.new(input: input, env: { "FLEET_RUN_ID" => "run/1", "A" => "1" },
                                              secret_env: { "VAULT_TOKEN" => "s.x" })
  end
  let(:run_dir) { backend.run_dir_for("run/1") }

  define_method(:info) { |command| described_class::ProcessInfo.new(ppid: 1, command: command) }

  after { FileUtils.rm_rf(root) }

  describe "#start" do
    before do
      allow(Process).to receive(:spawn).and_return(4242)
      allow(Process).to receive(:detach)
      allow(backend).to receive(:pause)
    end

    it "extracts the bundle, spawns the worker in its own group, and waits for the ready file" do
      allow(Process).to receive(:kill).with(0, 4242).and_return(1)
      beats = 0
      id = backend.start(request) do
        beats += 1
        File.write(File.join(run_dir, "ready"), "")
      end
      expect(id).to eq("local:4242")
      expect(beats).to eq(1)
      expect(File.read(File.join(run_dir, "bundle", "skills", "a.md"))).to eq("skill")
      expect(File.read(File.join(run_dir, "pid"))).to eq("4242")
      expect(File.read(File.join(run_dir, "owner"))).to eq(Process.pid.to_s)
      expect(File.read(File.join(run_dir, "run_id"))).to eq("run/1")
      expect(Process).to have_received(:spawn).with(
        hash_including("FLEET_RUN_ID" => "run/1", "A" => "1", "VAULT_TOKEN" => "s.x",
                       "FLEET_BUNDLE_DIR" => File.join(run_dir, "bundle"),
                       "FLEET_READY_FILE" => File.join(run_dir, "ready")),
        "/opt/fleet-sandbox", hash_including(pgroup: true, chdir: run_dir)
      )
      expect(Process).to have_received(:detach).with(4242)
    end

    it "unsets control's own AWS identity in the sandbox process, which otherwise inherits it" do
      quiet = described_class.new(root: root, sandbox_bin: "/x", ready_timeout: 0)
      allow(Process).to receive(:kill).with(0, 4242).and_return(1)
      quiet.start(request) { nil }
      expect(Process).to have_received(:spawn) do |child_env, *_rest|
        expect(child_env.slice(*Fleet::AwsCredentials::IDENTITY_ENV))
          .to eq(Fleet::AwsCredentials::IDENTITY_ENV.to_h { |name| [name, nil] })
        expect(child_env).to include("FLEET_RUN_ID" => "run/1", "VAULT_TOKEN" => "s.x")
      end
    end

    it "proceeds after the readiness timeout when the process is alive but silent" do
      quiet = described_class.new(root: root, sandbox_bin: "/x", ready_timeout: 0)
      allow(Process).to receive(:kill).with(0, 4242).and_return(1)
      expect(quiet.start(request) { raise "no heartbeat expected" }).to eq("local:4242")
    end

    it "raises when the process exits before becoming ready" do
      allow(Process).to receive(:kill).with(0, 4242).and_raise(Errno::ESRCH)
      allow(Process).to receive(:kill).with("TERM", -4242).and_raise(Errno::ESRCH)
      expect { backend.start(request) { nil } }.to raise_error(Fleet::Control::Sandbox::Error, /exited before/)
    end

    it "stops what it spawned when the start is interrupted before the sandbox is ready" do
      hasty = described_class.new(root: root, sandbox_bin: "/x", ready_timeout: 5, stop_grace: 0)
      allow(hasty).to receive(:pause)
      allow(Process).to receive(:kill).with(0, 4242).and_return(1)
      allow(Process).to receive(:kill).with("TERM", -4242).and_return(1)
      allow(Process).to receive(:kill).with("KILL", -4242).and_return(1)
      expect { hasty.start(request) { raise "activity canceled" } }.to raise_error(RuntimeError, "activity canceled")
      expect(Process).to have_received(:kill).with("TERM", -4242)
      expect(Process).to have_received(:kill).with("KILL", -4242)
    end

    it "replaces a stale run directory, stopping the sandbox an earlier attempt left in it" do
      FileUtils.mkdir_p(run_dir)
      File.write(File.join(run_dir, "stale"), "")
      File.write(File.join(run_dir, "pid"), "5151")
      allow(Process).to receive(:kill).with(0, 4242).and_return(1)
      allow(Process).to receive(:kill).with(0, 5151).and_return(1, 1, 1)
      allow(backend).to receive(:process_info).with(5151)
                                              .and_return(info("ruby /opt/fleet-sandbox"))
      allow(Process).to receive(:kill).with("TERM", -5151) do
        allow(Process).to receive(:kill).with(0, 5151).and_raise(Errno::ESRCH)
        1
      end
      backend.start(request) { File.write(File.join(run_dir, "ready"), "") }
      expect(Process).to have_received(:kill).with("TERM", -5151)
      expect(File).not_to exist(File.join(run_dir, "stale"))
    end
  end

  describe "#extract_bundle" do
    it "unpacks .tar.gz archives" do
      archive = File.join(root, "b.tar.gz")
      Zlib::GzipWriter.open(archive) { |gz| Minitar.pack(bundle_src, gz) }
      dest = File.join(root, "out-gz")
      backend.extract_bundle("file://#{archive}", dest)
      expect(Dir.glob(File.join(dest, "**", "a.md"))).not_to be_empty
    end

    it "unpacks .tar archives" do
      archive = File.join(root, "b.tar")
      File.open(archive, "wb") { |io| Minitar.pack(bundle_src, io) }
      dest = File.join(root, "out-tar")
      backend.extract_bundle("file://#{archive}", dest)
      expect(Dir.glob(File.join(dest, "**", "manifest.json"))).not_to be_empty
    end

    it "rejects non-file URIs and unknown formats" do
      expect { backend.extract_bundle("s3://bucket/b.tgz", root) }
        .to raise_error(Fleet::Control::Sandbox::Error, %r{file://})
      File.write(File.join(root, "b.zip"), "")
      expect { backend.extract_bundle("file://#{root}/b.zip", File.join(root, "o")) }
        .to raise_error(Fleet::Control::Sandbox::Error, /unsupported bundle/)
    end
  end

  describe "#stop" do
    before { allow(backend).to receive(:pause) }

    it "terminates the process group and removes the run directory" do
      FileUtils.mkdir_p(run_dir)
      probes = 0
      allow(Process).to receive(:kill).with(0, 4242) do
        probes += 1
        raise Errno::ESRCH if probes > 2

        1
      end
      allow(Process).to receive(:kill).with("TERM", -4242).and_return(1)
      backend.stop(run_id: "run/1", sandbox_id: "local:4242")
      expect(Process).to have_received(:kill).with("TERM", -4242)
      expect(Process).not_to have_received(:kill).with("KILL", -4242)
      expect(File).not_to exist(run_dir)
    end

    it "escalates to KILL when the process ignores TERM" do
      impatient = described_class.new(root: root, sandbox_bin: "/x", stop_grace: 0)
      allow(Process).to receive(:kill).with(0, 4242).and_return(1)
      allow(Process).to receive(:kill).with("TERM", -4242).and_raise(Errno::ESRCH)
      allow(Process).to receive(:kill).with("KILL", -4242).and_return(1)
      impatient.stop(run_id: "run/1", sandbox_id: "local:4242")
      expect(Process).to have_received(:kill).with("KILL", -4242)
    end

    it "also stops a sandbox the run directory records under another pid" do
      FileUtils.mkdir_p(run_dir)
      File.write(File.join(run_dir, "pid"), "5151")
      allow(Process).to receive(:kill).with(0, 4242).and_raise(Errno::ESRCH)
      allow(Process).to receive(:kill).with(0, 5151).and_return(1)
      allow(backend).to receive(:process_info).with(5151)
                                              .and_return(info("/opt/fleet-sandbox"))
      allow(Process).to receive(:kill).with("TERM", -5151) do
        allow(Process).to receive(:kill).with(0, 5151).and_raise(Errno::ESRCH)
        1
      end
      backend.stop(run_id: "run/1", sandbox_id: "local:4242")
      expect(Process).to have_received(:kill).with("TERM", -5151)
      expect(File).not_to exist(run_dir)
    end

    it "leaves a recorded pid alone once it belongs to another program" do
      FileUtils.mkdir_p(run_dir)
      File.write(File.join(run_dir, "pid"), "5151")
      allow(Process).to receive(:kill).with(0, 5151).and_return(1)
      allow(backend).to receive(:process_info).with(5151).and_return(nil, info("/usr/bin/vim"))
      backend.stop_run("run/1")
      FileUtils.mkdir_p(run_dir)
      File.write(File.join(run_dir, "pid"), "5151")
      backend.stop_run("run/1")
      expect(Process).not_to have_received(:kill).with("TERM", anything)
      expect(File).not_to exist(run_dir)
      backend.stop_run("run/1") # nothing recorded: a no-op
    end

    it "is a no-op for an already-dead process or a foreign sandbox id" do
      allow(Process).to receive(:kill).with(0, 7).and_raise(Errno::EPERM)
      backend.stop(run_id: "run/1", sandbox_id: "local:7")
      backend.stop(run_id: "run/1", sandbox_id: "k8s:ns/pod")
      expect(Process).not_to have_received(:kill).with("TERM", anything)
    end
  end

  describe "#recorded with real processes" do
    let(:bin) do
      path = File.join(root, "fleet-sandbox")
      File.write(path, "#!/bin/sh\nsleep 30\n")
      File.chmod(0o755, path)
      path
    end
    let(:real) { described_class.new(root: root, sandbox_bin: bin, ready_timeout: 0, poll_interval: 0.05) }

    define_method(:record) do |dir, pid|
      FileUtils.mkdir_p(File.join(root, dir))
      File.write(File.join(root, dir, "pid"), pid.to_s)
    end

    it "lists live sandboxes with their run and whether their spawner is gone, and nothing else" do
      id = real.start(request) { nil }
      pid = Integer(id.delete_prefix("local:"))
      dead = Process.spawn("true")
      Process.wait(dead)
      record("dead", dead)
      record("foreign", Process.pid) # alive, but not the sandbox binary
      record("garbage", "x")
      expect(real.recorded.map(&:to_h)).to eq([{ "run_id" => "run/1", "pid" => pid, "orphaned" => false }])
      expect(real.process_info(dead)).to be_nil

      File.write(File.join(run_dir, "owner"), "1") # recorded spawner is not our process: orphaned
      expect(real.recorded.first.orphaned).to be(true)
      File.delete(File.join(run_dir, "owner"), File.join(run_dir, "run_id")) # an older directory
      expect(real.recorded.map(&:to_h)).to eq([{ "run_id" => File.basename(run_dir), "pid" => pid,
                                                 "orphaned" => false }])

      real.stop_run("run/1")
      expect(real.alive?(pid)).to be(false)
      expect(real.recorded).to eq([])
    ensure
      Process.kill("KILL", -pid) if pid && real.alive?(pid)
    end
  end

  it "really sleeps in pause" do
    expect { backend.send(:pause, 0) }.not_to raise_error
  end

  it "reports its mode" do
    expect(backend.mode).to eq("local")
  end
end
