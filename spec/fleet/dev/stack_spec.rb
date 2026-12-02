# typed: false
# frozen_string_literal: true

require "securerandom"
require "stringio"
require "fleet/dev/stack"

RSpec.describe Fleet::Dev::Stack do
  let(:root) { File.expand_path("../../..", __dir__) }
  let(:project) { "spec-#{SecureRandom.hex(3)}" }
  let(:work_dir) { File.join(root, "tmp", "dev", project) }
  let(:out) { StringIO.new }
  let(:compose) do
    instance_double(Fleet::Dev::Compose, running: ["postgres"], port_owners: { 1 => "x" }, up: nil, down: nil,
                                         ps: "NAME STATUS\n")
  end
  let(:health) { instance_double(Fleet::Dev::Health) }
  let(:supervisor) do
    typed_double(Fleet::Dev::Supervisor, start: 1, names: %w[rails brain control], stop_all: nil, exited: nil,
                                         status: nil)
  end
  let(:seen) { Hash.new { |hash, key| hash[key] = [] } }
  let(:failing_task) { nil }
  let(:before_probe) { ->(_what) {} }

  %i[waits tasks handlers sleeps].each { |key| define_method(key) { seen[key] } }

  define_method(:config) do |env = {}|
    Fleet::Dev::Config.from_env({ "FLEET_DEV_PROJECT" => project, **env }, root: root)
  end

  # A Rails task succeeds unless it is `failing_task`; each pause between supervision
  # checks delivers Ctrl-C to the installed handler.
  define_method(:run_task) do |env, argv, chdir|
    tasks << [argv, chdir, env["RAILS_ENV"]]
    argv.last != failing_task
  end

  define_method(:pause) do |ms|
    sleeps << ms
    handlers.each(&:call)
  end

  define_method(:stack) do |env = {}, **opts|
    described_class.new(config(env), out: out, compose: compose, health: health, supervisor: supervisor,
                                     system: method(:run_task).to_proc, trap: ->(h) { handlers << h },
                                     sleeper: method(:pause).to_proc, alive: ->(_) { false },
                                     kill: ->(*_) { raise "unexpected kill" }, ruby: "ruby", **opts)
  end

  define_method(:pid_file) { |text| FileUtils.mkdir_p(work_dir) && File.write(File.join(work_dir, "dev.pid"), text) }

  before do
    allow(Fleet::Dev::Ports).to receive(:check!)
    allow(supervisor).to receive(:log_path) { |name| File.join(work_dir, "logs", "#{name}.log") }
    allow(health).to receive(:wait) do |what, &probe|
      waits << what
      before_probe.call(what)
      probe.call if what.match?(/to start|Rails server/)
    end
    FileUtils.mkdir_p(File.join(work_dir, "logs"))
    File.write(File.join(work_dir, "logs", "brain.log"), "brain worker polling\n")
    File.write(File.join(work_dir, "logs", "control.log"), "")
    stub_request(:get, "http://127.0.0.1:53000/healthz").to_return(status: 200)
  end

  after { FileUtils.rm_rf(work_dir) }

  it "starts the services, prepares the database, waits for each process and supervises until Ctrl-C" do
    cfg = config
    expect(stack.up).to eq(0)
    expect(Fleet::Dev::Ports).to have_received(:check!)
      .with(cfg.host_ports(cfg.services - ["postgres"]), variables: hash_including("rails" => "FLEET_DEV_RAILS_PORT"),
                                                         owners: { 1 => "x" })
    expect(compose).to have_received(:up)
    expect(waits).to eq(["Postgres at #{cfg.database_url}", "Temporal at #{cfg.temporal_address}",
                         "the Temporal UI", "ElasticMQ", "the fake LLM", "brain to start", "control to start",
                         "the Rails server"])
    expect(tasks).to eq([[%w[ruby bin/rails db:prepare], root, "development"],
                         [%w[ruby bin/rails dev:seed], root, "development"]])
    expect(File.file?(cfg.model_config_path)).to be(true)
    expect(sleeps).to eq([200])
    expect(File.exist?(File.join(work_dir, "dev.pid"))).to be(false)
    expect(out.string).to include("fleet is up (project #{project}", "stopping rails, brain, control...",
                                  "stopped. Containers keep running")
    expect(supervisor).to have_received(:stop_all)
  end

  it "runs Rails on the configured port and each worker from its bin script" do
    stack.up
    expect(supervisor).to have_received(:start)
      .with("rails", ["ruby", "bin/rails", "server", "-b", "127.0.0.1", "-p", "53000", "-P",
                      File.join(work_dir, "rails.pid")], hash_including("RAILS_ENV" => "development"))
    expect(supervisor).to have_received(:start).with("brain", %w[ruby bin/fleet-brain],
                                                     hash_including("FLEET_EAGER_LOAD" => "1"))
    expect(supervisor).to have_received(:start).with("control", %w[ruby bin/fleet-control],
                                                     hash_including("AWS_REGION"))
  end

  it "returns 1 and stops the rest when a process exits" do
    answers = [nil, nil, nil, "control"]
    allow(supervisor).to receive(:exited) { answers.shift }
    expect(stack.up).to eq(1)
    expect(out.string).to include("control exited (); stopping. Log: #{File.join(work_dir, 'logs', 'control.log')}")
    expect(sleeps).to be_empty
    expect(supervisor).to have_received(:stop_all)
  end

  it "refuses to start a second up for the same project" do
    pid_file("#{Process.pid}\n")
    expect { stack(alive: ->(pid) { pid == Process.pid }).up }
      .to raise_error(Fleet::Dev::Error, /already running for #{project} \(pid #{Process.pid}\)/)
    expect(compose).not_to have_received(:up)
  end

  context "when a Rails task fails" do
    let(:failing_task) { "db:prepare" }

    it "raises before starting any process" do
      allow(supervisor).to receive(:names).and_return([])
      expect { stack.up }.to raise_error(Fleet::Dev::Error, "bin/rails db:prepare failed")
      expect(supervisor).not_to have_received(:start)
      expect(supervisor).not_to have_received(:stop_all)
      expect(out.string).not_to include("stopping")
    end
  end

  it "aborts the start-up when a process exits before it is ready" do
    allow(supervisor).to receive(:exited).and_return("brain")
    expect { stack.up }.to raise_error(Fleet::Dev::Error, %r{brain exited during startup; see .*/logs/brain\.log})
    expect(out.string).to include("stopping rails, brain, control...")
  end

  context "when Ctrl-C arrives during start-up" do
    let(:before_probe) { ->(what) { handlers.each(&:call) if what == "control to start" } }

    it "aborts the wait" do
      expect { stack.up }.to raise_error(Fleet::Dev::Error, "interrupted")
      expect(waits.last).to eq("control to start")
    end
  end

  it "with every option and a real LLM, writes the OpenAPPA policy and passes the provider keys to the brain" do
    env = { "FLEET_DEV_LLM" => "real", "FLEET_DEV_VAULT" => "1", "FLEET_DEV_APPA" => "1", "FLEET_DEV_SOURCE_DB" => "1" }
    cfg = config(env)
    expect(stack(env, providers: -> { { "ANTHROPIC_API_KEY" => "sk-test" } }).up).to eq(0)
    expect(waits).to include("the source database", "Vault", "the OpenAPPA runtime")
    expect(waits).not_to include("the fake LLM")
    expect(File.read(cfg.appa_policy_path)).not_to be_empty
    expect(File.exist?(cfg.model_config_path)).to be(false)
    expect(supervisor).to have_received(:start)
      .with("brain", anything, hash_including("ANTHROPIC_API_KEY" => "sk-test"))
  end

  it "down stops the containers and keeps the data, building its own supervisor" do
    s = described_class.new(config, out: out, compose: compose, health: health)
    expect(s.down).to eq(0)
    expect(compose).to have_received(:down).with(volumes: false)
    expect(out.string).to eq("#{project}: stopped; data kept\n")
  end

  it "reset interrupts a running up, waits for it, and removes everything but the secrets" do
    pid_file("4242\n")
    secrets = Fleet::Dev::Secrets.load_or_create(config.secrets_path)
    answers = [true, true, false]
    kills = []
    s = stack(alive: ->(_) { answers.shift }, kill: ->(sig, pid) { kills << [sig, pid] })
    expect(s.down(volumes: true)).to eq(0)
    expect(kills).to eq([["INT", 4242]])
    expect(sleeps).to eq([200])
    expect(compose).to have_received(:down).with(volumes: true)
    expect(Dir.children(work_dir)).to eq(["secrets.json"])
    expect(Fleet::Dev::Secrets.load_or_create(config.secrets_path).serialize).to eq(secrets.serialize)
    expect(out.string).to include("containers, volumes and generated files removed (secrets kept)")
  end

  it "seed runs the Rails seed task" do
    expect(stack.seed).to eq(0)
    expect(tasks.map(&:first)).to eq([%w[ruby bin/rails dev:seed]])
  end

  it "status lists the containers, the running up and each URL" do
    pid_file("77\n")
    password = Fleet::Dev::Secrets.load_or_create(config.secrets_path).ui_password
    stub_request(:get, "http://127.0.0.1:53000/ui").with(basic_auth: ["dev", password]).to_return(status: 200)
    stub_request(:get, "http://127.0.0.1:58233/").to_return(status: 503)
    stub_request(:get, "http://127.0.0.1:58080/_fake/health").to_timeout
    expect(stack(alive: ->(pid) { pid == 77 }).status).to eq(0)
    expect(out.string).to eq(<<~TEXT)
      NAME STATUS
      processes: running (bin/dev up, pid 77)
      gateway      up   http://127.0.0.1:53000/healthz
      web UI       up   http://127.0.0.1:53000/ui
      temporal UI  down http://127.0.0.1:58233
      fake LLM     down http://127.0.0.1:58080/_fake/health
    TEXT
  end

  it "status with a real LLM has no fake LLM row and ignores a garbage pid file" do
    pid_file("garbage")
    stub_request(:get, /127\.0\.0\.1/).to_return(status: 200)
    stack({ "FLEET_DEV_LLM" => "real" }).status
    expect(out.string).to include("processes: not running\n", "temporal UI  up ")
    expect(out.string).not_to include("fake LLM")
  end

  it "running_pid is nil without a pid file or when that process is gone" do
    expect(stack(alive: ->(_) { true }).running_pid).to be_nil
    pid_file("123")
    expect(stack.running_pid).to be_nil
    expect(stack(alive: ->(_) { true }).running_pid).to eq(123)
  end

  it "ALIVE probes a pid with signal 0" do
    dead = Process.spawn(RbConfig.ruby, "-e", "exit")
    Process.wait(dead)
    expect(described_class::ALIVE.call(Process.pid)).to be(true)
    expect(described_class::ALIVE.call(dead)).to be(false)
    expect(described_class::ALIVE.call(1)).to be(true)
  end

  it "TRAP installs the handler for INT and TERM" do
    calls = 0
    previous = %w[INT TERM].to_h { |sig| [sig, Signal.trap(sig, "DEFAULT")] }
    described_class::TRAP.call(-> { calls += 1 })
    previous.each { |sig, old| Signal.trap(sig, old).call }
    expect(calls).to eq(2)
  end
end
