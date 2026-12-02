# typed: false
# frozen_string_literal: true

require "tmpdir"
require "fleet/dev/compose"

RSpec.describe Fleet::Dev::Compose do
  let(:config) { Fleet::Dev::Config.from_env({ "FLEET_DEV_PROJECT" => "proj" }, root: "/repo") }
  let(:calls) { [] }
  let(:base) { %w[podman compose -p proj -f /repo/compose.dev.yaml] }
  let(:all_profiles) { %w[--profile fake-llm --profile source-db --profile vault --profile appa] }

  define_method(:compose) do |output: "", ok: true, system_ok: true|
    runner = lambda do |env, argv, chdir|
      calls << [env, argv, chdir]
      [output, ok]
    end
    system = lambda do |env, argv, chdir|
      calls << [env, argv, chdir]
      system_ok
    end
    described_class.new(config, runner: runner, system: system)
  end

  it "starts the configured services under their profiles, with the compose environment" do
    compose.up
    env, argv, chdir = calls.fetch(0)
    expect(argv).to eq(base + %w[--profile fake-llm up -d postgres temporal sqs fake-llm])
    expect(env).to include("PODMAN_COMPOSE_WARNING_LOGS" => "false", "FLEET_DEV_PROJECT" => "proj")
    expect(chdir).to eq("/repo")
  end

  it "stops every profile's services, deleting volumes only when asked" do
    compose.down
    compose.down(volumes: true)
    expect(calls.map { |c| c[1] })
      .to eq([base + all_profiles + %w[down --remove-orphans], base + all_profiles + %w[down --remove-orphans -v]])
  end

  it "raises when a streamed command fails" do
    expect { compose(system_ok: false).up }
      .to raise_error(Fleet::Dev::Error, /\Apodman compose -p proj .* up -d .* failed\z/)
  end

  it "lists running services and the ps table" do
    expect(compose(output: "postgres\n\n sqs \n").running).to eq(%w[postgres sqs])
    expect(calls.last[1]).to eq(base + all_profiles + %w[ps --services --filter status=running])
    expect(compose(output: "table").ps).to eq("table")
    expect(calls.last[1]).to eq(base + all_profiles + ["ps"])
  end

  it "raises with the output when a captured command fails" do
    expect { compose(output: "boom", ok: false).ps }
      .to raise_error(Fleet::Dev::Error, "#{(base + all_profiles + ['ps']).join(' ')} failed:\nboom")
  end

  it "follows a service's log on the terminal" do
    expect(compose(system_ok: false).logs("postgres")).to be(false)
    expect(calls.last[1]).to eq(base + all_profiles + %w[logs -f --tail 100 postgres])
  end

  it "maps host ports to containers, or nothing when podman ps fails" do
    expect(compose(output: "pg\t127.0.0.1:5432->5432/tcp\n").port_owners).to eq(5432 => "pg")
    expect(calls.last).to eq([{}, ["podman", "ps", "--format", "{{.Names}}\t{{.Ports}}"], "/repo"])
    expect(compose(output: "pg\t127.0.0.1:5432->5432/tcp\n", ok: false).port_owners).to eq({})
  end

  it "runs commands for real by default" do
    dir = Dir.mktmpdir("compose")
    expect(described_class::CAPTURE.call({ "X" => "1" }, ["sh", "-c", "echo $X; pwd"], dir).first)
      .to eq("1\n#{File.realpath(dir)}\n")
    expect(described_class::CAPTURE.call({}, ["false"], dir)).to eq(["", false])
    expect(described_class::SYSTEM.call({}, ["true"], dir)).to be(true)
    expect(described_class::SYSTEM.call({}, ["false"], dir)).to be(false)
  ensure
    FileUtils.rm_rf(dir)
  end
end
