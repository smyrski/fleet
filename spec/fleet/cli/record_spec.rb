# typed: false
# frozen_string_literal: true

require "fileutils"
require "stringio"
require "tmpdir"
require "yaml"
require "fleet/cli"
require "support/factories"

RSpec.describe Fleet::CLI::Record do
  subject(:command) { described_class.new(out: out, env: env, connect: connect) }

  let(:out) { StringIO.new }
  let(:env) { { "DATABASE_URL" => "postgres://env/db" } }
  let(:store) { Fleet::Registry::MemoryStore.new }
  let(:urls) { [] }
  let(:connect) do
    lambda do |url|
      urls << url
      store
    end
  end
  let(:dir) { Dir.mktmpdir("fleet-record") }

  before do
    outcome = Fleet::Contracts::RunOutcome.new(status: "succeeded", summary: "ok")
    store.create_run(Factories.run_record(status: "succeeded", outcome: outcome))
  end

  after { FileUtils.rm_rf(dir) }

  it "prints the case to stdout, reading DATABASE_URL by default" do
    expect(command.run(["run_1", "--rubric", "says ok", "--rubric", "is short"])).to eq(0)
    doc = YAML.safe_load(out.string)
    expect(doc.slice("rubric", "expect")).to eq("rubric" => ["says ok", "is short"],
                                                "expect" => { "status" => "succeeded", "tools_called" => [] })
    expect(urls).to eq(["postgres://env/db"])
  end

  it "writes the case under the agent's tests/cases, or to --out" do
    expect(command.run(["run_1", "--agent-dir", dir, "--database-url", "postgres://flag/db"])).to eq(0)
    path = File.join(dir, "tests", "cases", "recorded_run_1.yaml")
    expect(out.string).to eq("wrote #{path}\n")
    expect(YAML.safe_load_file(path)["baseline"]["run_id"]).to eq("run_1")
    expect(urls).to eq(["postgres://flag/db"])

    expect(command.run(["run_1", "--agent-dir", dir, "--name", "rollback"])).to eq(0)
    expect(File).to exist(File.join(dir, "tests", "cases", "rollback.yaml"))
    out_file = File.join(dir, "elsewhere", "x.yaml")
    expect(command.run(["run_1", "--agent-dir", dir, "--out", out_file])).to eq(0)
    expect(File).to exist(out_file)
  end

  it "reports usage errors and runs it cannot record" do
    expect { expect(command.run([])).to eq(2) }.to output(/usage: fleet record/).to_stderr
    no_db = described_class.new(out: out, env: {}, connect: connect)
    expect { expect(no_db.run(["run_1"])).to eq(2) }.to output(/usage: fleet record/).to_stderr
    expect { expect(command.run(["run_1", "--bogus"])).to eq(2) }.to output(/invalid option: --bogus/).to_stderr
    expect { expect(command.run(["nope"])).to eq(1) }.to output(/fleet record: unknown run nope/).to_stderr
  end

  it "connects to the Postgres registry through the boot file by default" do
    allow(Fleet::CLI::Harness).to receive(:database_store).with("postgres://env/db", env).and_return(store)
    expect(described_class.new(out: out, env: env).run(["run_1"])).to eq(0)
    expect(Fleet::CLI::Harness).to have_received(:database_store)
  end
end
