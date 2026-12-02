# typed: false
# frozen_string_literal: true

require "open3"
require "zlib"
require "fleet/controller"
require "support/agent_fixture"

RSpec.describe Fleet::Controller::Bundle do
  let(:root) { AgentFixture.write_repo_root(AgentFixture.tmpdir) }
  let(:catalog) { Fleet::Controller::Catalog.load(root) }
  let(:introspector) { AgentFixture::FakeIntrospector.new }
  let(:dir) { AgentFixture.write_agent(File.join(root, "agents", "full")) }
  let(:out) { File.join(root, "out") }
  let(:now) { Time.utc(2026, 10, 31, 12, 0, 0) }
  let(:ok) { instance_double(Process::Status, success?: true) }

  before { allow(Open3).to receive(:capture2e).and_return(["abc123\n", ok]) }
  after { FileUtils.rm_rf(root) }

  define_method(:build) do |now: self.now|
    described_class.build(dir, catalog, out_dir: out, introspector: introspector, repo_root: root, now: now)
  end

  define_method(:entries) do |path|
    tar = Zlib::GzipReader.new(File.open(path, "rb")).read
    reader = Minitar::Reader.new(StringIO.new(tar))
    reader.each_entry.to_h { |e| [e.full_name, e.directory? ? :dir : [e.mode, e.mtime, e.read]] }
  end

  it "writes a content-addressed tar.gz with manifest.json and appa.toml" do
    result = build
    expect(result.bundle_hash).to match(/\Asha256:[0-9a-f]{64}\z/)
    hex = result.bundle_hash.delete_prefix("sha256:")
    expect(result.bundle_path).to eq(File.join(out, "#{hex}.tar.gz"))
    expect(File.file?(File.join(out, "#{hex}.manifest.json"))).to be(true)
    expect(File.file?(File.join(out, "#{hex}.appa.toml"))).to be(true)
    expect(TomlRB.parse(result.appa_toml)["policy"]["version"]).to eq(2)

    manifest = result.manifest
    expect(manifest["manifest_version"]).to eq(1)
    expect(manifest["agent"]).to eq({ "team" => "payments", "name" => "full" })
    expect(manifest["bundle_hash"]).to eq(result.bundle_hash)
    expect(manifest["built_at"]).to eq("2026-10-31T12:00:00Z")
    expect(manifest["commit_sha"]).to eq("abc123")
    expect(manifest["owners"]).to eq(["@payments-oncall"])
    expect(manifest["rollout"]).to include("strategy" => "canary", "percent" => 10, "duration_seconds" => 3600)
    expect(manifest["source_files"]).to eq(%w[agent.md agent.yaml scripts/one.py scripts/two.rb skills/one.md
                                              skills/shared/kubernetes-basics.md])
    plan = Fleet::Contracts::RunPlan.from_hash(manifest["plan"])
    expect(plan.bundle_hash).to eq(result.bundle_hash)
    expect(plan.tools.map(&:name)).to include("scripts__one")

    files = entries(result.bundle_path)
    expect(files["skills"]).to eq(:dir)
    expect(files["skills/shared"]).to eq(:dir)
    expect(files["skills/shared/kubernetes-basics.md"].last).to include("Basics.")
    expect(files["manifest.json"].last).to eq("#{JSON.pretty_generate(manifest)}\n")
    expect(files["appa.toml"].last).to eq(result.appa_toml)
    expect(files["agent.yaml"][0..1]).to eq([0o644, 0])
    expect(Open3).to have_received(:capture2e).with("git", "-C", dir, "rev-parse", "HEAD")
  end

  it "is deterministic: the same inputs give the same hash and bytes, and content changes the hash" do
    first = build
    bytes = File.binread(first.bundle_path)
    second = build
    expect(second.bundle_hash).to eq(first.bundle_hash)
    expect(File.binread(second.bundle_path)).to eq(bytes)
    later = build(now: now + 60)
    expect(later.bundle_hash).to eq(first.bundle_hash)
    expect(File.binread(later.bundle_path)).not_to eq(bytes)
    File.write(File.join(dir, "agent.md"), "#{AgentFixture::AGENT_MD}\nMore.\n")
    expect(build.bundle_hash).not_to eq(first.bundle_hash)
  end

  it "excludes VCS, cache and compiled files and skips missing shared skills" do
    FileUtils.mkdir_p(File.join(dir, ".git"))
    File.write(File.join(dir, ".git", "HEAD"), "ref")
    FileUtils.mkdir_p(File.join(dir, "scripts", "__pycache__"))
    File.write(File.join(dir, "scripts", "__pycache__", "x.pyc"), "")
    File.write(File.join(dir, "scripts", "one.pyc"), "")
    File.write(File.join(dir, ".DS_Store"), "")
    File.delete(File.join(root, "skills", "kubernetes-basics.md"))
    expect(build.manifest["source_files"]).to eq(%w[agent.md agent.yaml scripts/one.py scripts/two.rb skills/one.md])
  end

  it "records a nil commit sha when git fails or is missing" do
    allow(Open3).to receive(:capture2e).and_return(["fatal: not a git repository", instance_double(Process::Status,
                                                                                                   success?: false)])
    expect(build.manifest["commit_sha"]).to be_nil
    allow(Open3).to receive(:capture2e).and_raise(Errno::ENOENT)
    expect(build.manifest["commit_sha"]).to be_nil
  end
end
