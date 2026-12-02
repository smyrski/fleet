# typed: false
# frozen_string_literal: true

require "securerandom"
require "shellwords"
require "stringio"
require "tmpdir"
require "fleet/dev/cli"

RSpec.describe Fleet::Dev::CLI do
  let(:root) { Dir.mktmpdir("dev-cli") }
  let(:env) { { "FLEET_DEV_PROJECT" => "spec-#{SecureRandom.hex(3)}" } }
  let(:out) { StringIO.new }
  let(:err) { StringIO.new }
  let(:stack) { instance_double(Fleet::Dev::Stack, up: 0, down: 0, status: 0, seed: 0) }
  let(:trigger) { instance_double(Fleet::Dev::Trigger, run: 0) }
  let(:configs) { [] }
  let(:execs) { [] }
  let(:exec_ok) { true }

  define_method(:cli) do
    described_class.new(root: root, env: env, out: out, err: err,
                        stack: lambda { |config|
                          configs << config
                          stack
                        },
                        trigger: ->(_config, _secrets) { trigger },
                        exec: lambda { |argv|
                          execs << argv
                          exec_ok
                        })
  end

  define_method(:log_dir) { Fleet::Dev::Config.from_env(env, root: root).log_dir }

  after { FileUtils.rm_rf(root) }

  it "prints the usage on stderr with status 2 without a command, and on stdout when asked" do
    expect(cli.run([])).to eq(2)
    expect(err.string).to eq(described_class::USAGE)
    %w[help -h --help].each { |command| expect(cli.run([command])).to eq(0) }
    expect(out.string).to eq(described_class::USAGE * 3)
  end

  it "dispatches up, down, reset, status and seed to the stack" do
    expect(%w[up down reset status seed].map { |command| cli.run([command]) }).to eq([0] * 5)
    expect(stack).to have_received(:up)
    expect(stack).to have_received(:down).with(no_args)
    expect(stack).to have_received(:down).with(volumes: true)
    expect(stack).to have_received(:status)
    expect(stack).to have_received(:seed)
    expect(configs.map(&:project).uniq).to eq([env["FLEET_DEV_PROJECT"]])
    expect(configs.first.root).to eq(root)
  end

  it "passes trigger's kind and argument through, creating the secrets" do
    expect(cli.run(["trigger", "hello", '{"name":"x"}'])).to eq(0)
    expect(trigger).to have_received(:run).with("hello", '{"name":"x"}')
    expect(File.file?(Fleet::Dev::Config.from_env(env, root: root).secrets_path)).to be(true)
  end

  it "rejects an unknown command with the usage and status 2" do
    expect(cli.run(["bogus"])).to eq(2)
    expect(err.string).to start_with("bin/dev: unknown command \"bogus\"\n\nusage: bin/dev <command>")
  end

  it "reports a bin/dev error with status 1" do
    env["FLEET_DEV_LLM"] = "maybe"
    expect(cli.run(["up"])).to eq(1)
    expect(err.string).to eq("bin/dev: FLEET_DEV_LLM must be fake or real, not \"maybe\"\n")
  end

  it "follows all three process logs, or one" do
    expect(cli.run(["logs"])).to eq(0)
    expect(cli.run(%w[logs brain])).to eq(0)
    all = %w[rails brain control].map { |n| File.join(log_dir, "#{n}.log") }
    expect(execs).to eq([["tail", "-n", "50", "-F", *all], ["tail", "-n", "50", "-F", all[1]]])
  end

  context "when tail fails" do
    let(:exec_ok) { false }

    it "returns 1" do
      expect(cli.run(%w[logs control])).to eq(1)
    end
  end

  it "follows a container's log through compose" do
    compose = instance_double(Fleet::Dev::Compose)
    allow(Fleet::Dev::Compose).to receive(:new).and_return(compose)
    allow(compose).to receive(:logs).and_return(true, false)
    expect(cli.run(%w[logs postgres])).to eq(0)
    expect(cli.run(%w[logs temporal])).to eq(1)
    expect(compose).to have_received(:logs).with("postgres")
    expect(Fleet::Dev::Compose).to have_received(:new).twice.with(having_attributes(project: env["FLEET_DEV_PROJECT"]))
  end

  it "prints shell exports for the gateway, tokens and URLs" do
    expect(cli.run(["env"])).to eq(0)
    config = Fleet::Dev::Config.from_env(env, root: root)
    secrets = Fleet::Dev::Secrets.load_or_create(config.secrets_path)
    lines = out.string.lines(chomp: true)
    expect(lines).to include("export FLEET_GATEWAY_URL=http://127.0.0.1:53000",
                             "export FLEET_API_TOKEN=#{secrets.webhook('api')}",
                             "export FLEET_UI_PASSWORD=#{Shellwords.escape(secrets.ui_password)}",
                             "export FLEET_DEV_QUEUE_URL=#{config.queue_url}")
    expect(lines.size).to eq(8)
    expect(lines).to all(start_with("export "))
  end

  it "builds a real Trigger by default" do
    default = described_class.new(root: root, env: env, out: out, err: err)
    expect(default.run(%w[trigger nope])).to eq(1)
    expect(err.string).to include("usage: bin/dev trigger hello")
  end

  it "builds a real Stack by default whose providers come from .env, the shell winning" do
    File.write(File.join(root, ".env"), "ANTHROPIC_API_KEY=from-dotenv\nOPENAI_API_KEY=dotenv-openai\n")
    env["OPENAI_API_KEY"] = "from-shell"
    built = {}
    allow(Fleet::Dev::Stack).to receive(:new) do |_config, **opts|
      built.merge!(opts)
      stack
    end
    described_class.new(root: root, env: env, out: out, err: err).run(["status"])
    expect(stack).to have_received(:status)
    expect(built[:out]).to be(out)
    expect(built[:providers].call).to eq("ANTHROPIC_API_KEY" => "from-dotenv", "OPENAI_API_KEY" => "from-shell")
  end

  it "reads providers from the shell alone without a .env" do
    env["GEMINI_API_KEY"] = "g"
    expect(described_class.new(root: root, env: env).send(:providers)).to eq("GEMINI_API_KEY" => "g")
  end
end
