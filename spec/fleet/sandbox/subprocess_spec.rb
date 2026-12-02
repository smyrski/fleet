# typed: false
# frozen_string_literal: true

require "tmpdir"
require "fleet/sandbox/subprocess"

RSpec.describe Fleet::Sandbox::Subprocess do
  let(:options) { described_class::Options }

  it "captures stdout, stderr and the exit code with a curated environment" do
    result = described_class.run(["/bin/sh", "-c", 'echo "hi $FOO"; echo err >&2; exit 3'],
                                 options.new(env: { "FOO" => "bar" }))
    expect(result.stdout).to eq("hi bar\n")
    expect(result.stderr).to eq("err\n")
    expect(result.exit_code).to eq(3)
    expect(result.success?).to be(false)
    expect(result.duration_ms).to be >= 0
  end

  it "feeds stdin and runs in the requested directory" do
    Dir.mktmpdir do |dir|
      result = described_class.run(["/bin/sh", "-c", "cat; pwd"], options.new(stdin: "in\n", chdir: dir))
      expect(result.success?).to be(true)
      expect(result.stdout).to eq("in\n#{File.realpath(dir)}\n")
    end
  end

  it "kills the process group on timeout" do
    result = described_class.run(["/bin/sh", "-c", "sleep 5; echo late"], options.new(timeout: 0.2))
    expect(result.timed_out).to be(true)
    expect(result.exit_code).to be_nil
    expect(result.success?).to be(false)
    expect(result.stdout).to eq("")
  end

  it "honors cancellation and heartbeats while waiting" do
    beats = 0
    stub_const("Fleet::Sandbox::Subprocess::HEARTBEAT_INTERVAL", 0.05)
    calls = 0
    result = described_class.run(["/bin/sh", "-c", "sleep 5"],
                                 options.new(timeout: 5.0, heartbeat: -> { beats += 1 },
                                             canceled: -> { (calls += 1) > 3 }))
    expect(result.canceled).to be(true)
    expect(result.timed_out).to be(false)
    expect(beats).to be >= 1
  end

  it "ignores a child that already exited when killing and a closed stdin pipe" do
    allow(Process).to receive(:kill).and_raise(Errno::ESRCH)
    expect(described_class.kill_group(999_999, canceled: false)).to eq(exit_code: nil, timed_out: true,
                                                                       canceled: false)
    allow(Process).to receive(:kill).with("-TERM", 1).and_raise(Errno::EPERM)
    allow(Process).to receive(:kill).with("TERM", 1).and_raise(Errno::EPERM)
    expect { described_class.signal_group(1, "TERM") }.not_to raise_error
    result = described_class.run(["/bin/sh", "-c", "exit 0"], options.new(stdin: "x" * 200_000))
    expect(result.exit_code).to eq(0)
  end

  it "reports the kill as done when the child was reaped elsewhere" do
    allow(Process).to receive(:kill)
    allow(Process).to receive(:wait2).and_raise(Errno::ECHILD)
    expect(described_class.kill_group(4242, canceled: true)).to eq(exit_code: nil, timed_out: false, canceled: true)
  end

  it "does not mask a failure to create the capture files" do
    allow(Tempfile).to receive(:new).and_raise(Errno::ENOSPC)
    expect { described_class.run(["/bin/sh", "-c", "true"]) }.to raise_error(Errno::ENOSPC)
  end

  it "escalates to SIGKILL when SIGTERM is ignored" do
    result = described_class.run(["/bin/sh", "-c", "trap '' TERM; sleep 5"], options.new(timeout: 0.2))
    expect(result.timed_out).to be(true)
  end
end
