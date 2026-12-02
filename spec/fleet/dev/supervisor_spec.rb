# typed: false
# frozen_string_literal: true

require "rbconfig"
require "stringio"
require "tmpdir"
require "fleet/dev/supervisor"

RSpec.describe Fleet::Dev::Supervisor do
  let(:dir) { Dir.mktmpdir("supervisor") }
  let(:out) { StringIO.new }
  let(:log_dir) { File.join(dir, "logs") }
  let(:spawned) { [] }

  define_method(:supervisor) do |**opts|
    described_class.new(root: dir, log_dir: log_dir, out: out, **opts)
  end

  define_method(:ruby) { |code| [RbConfig.ruby, "-e", code] }

  define_method(:wait_until) do |&condition|
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
    sleep(0.02) until condition.call || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
  end

  define_method(:wait_exited) do |sup|
    name = nil
    wait_until { name = sup.exited }
    name
  end

  after do
    spawned.each do |pid|
      Process.kill("KILL", -pid)
    rescue Errno::ESRCH, Errno::EPERM
      nil
    end
    FileUtils.rm_rf(dir)
  end

  it "prefixes every line with the process name, completes a final partial line, and logs it" do
    sup = supervisor
    sup.start("one", ruby('puts "a"; $stdout.flush; print "b"'), {})
    expect(sup.names).to eq(["one"])
    expect(wait_exited(sup)).to eq("one")
    expect(sup.exited).to eq("one")
    expect(sup.status("one")&.success?).to be(true)
    sup.stop_all
    expect(out.string).to eq("one      | a\none      | b\n")
    expect(File.read(sup.log_path("one"))).to eq("a\nb")
  end

  it "colours each label by start order and passes the environment" do
    sup = supervisor(color: true)
    sup.start("one", ruby("puts 1"), {})
    wait_exited(sup)
    sup.start("two", ruby('puts ENV.fetch("GREETING")'), { "GREETING" => "hi" })
    wait_until { File.read(sup.log_path("two")) == "hi\n" }
    sup.stop_all
    expect(out.string).to include("\e[36mone      | \e[0m1\n", "\e[35mtwo      | \e[0mhi\n")
  end

  it "reports nil from exited while everything runs, and stop_all ends them with TERM" do
    sup = supervisor
    spawned << sup.start("sleeper", ruby('puts "up"; $stdout.flush; sleep 30'), {})
    wait_until { File.read(sup.log_path("sleeper")) == "up\n" }
    expect(sup.exited).to be_nil
    sup.stop_all
    expect(sup.status("sleeper")&.termsig).to eq(Signal.list.fetch("TERM"))
    expect(sup.exited).to eq("sleeper")
  end

  it "sends KILL to a process still running when the grace period expires" do
    times = [0, 0, 10_000]
    sup = supervisor(clock: -> { times.shift || 10_000 })
    code = 'trap("TERM") { puts "ignored"; $stdout.flush }; puts "ready"; $stdout.flush; sleep 30'
    spawned << sup.start("stubborn", ruby(code), {})
    wait_until { File.read(sup.log_path("stubborn")).include?("ready") }
    sup.stop_all(grace_ms: 1_000)
    expect(sup.status("stubborn")&.termsig).to eq(Signal.list.fetch("KILL"))
  end

  it "skips a child someone else already reaped" do
    sup = supervisor
    pid = sup.start("gone", ruby("exit 0"), {})
    Process.wait(pid)
    sup.stop_all
    expect(sup.status("gone")).to be_nil
  end

  it "kills the process group of each sandbox pid file and ignores stale or garbage ones" do
    root = File.join(dir, "sandboxes")
    live = Process.spawn(*ruby("sleep 30"), pgroup: true)
    spawned << live
    stale = Process.spawn(*ruby("exit 0"), pgroup: true)
    Process.wait(stale)
    { "live" => live.to_s, "stale" => "#{stale}\n", "garbage" => "nope" }.each do |run, text|
      FileUtils.mkdir_p(File.join(root, run))
      File.write(File.join(root, run, "pid"), text)
    end
    expect(described_class.kill_sandboxes(root)).to eq(1)
    _, status = Process.wait2(live)
    expect(status.termsig).to eq(Signal.list.fetch("KILL"))
    expect(described_class.kill_sandboxes(File.join(dir, "none"))).to eq(0)
  end
end
