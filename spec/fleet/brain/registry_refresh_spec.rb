# typed: false
# frozen_string_literal: true

require "logger"
require "fileutils"
require "tmpdir"
require "fleet/brain"

RSpec.describe Fleet::Brain::RegistryRefresh do
  let(:models) { instance_double(RubyLLM::Models, all: [1, 2]) }
  let(:log) { StringIO.new }
  let(:logger) { Logger.new(log) }
  let(:dir) { Dir.mktmpdir }

  before { allow(RubyLLM).to receive(:models).and_return(models) }

  after { FileUtils.rm_rf(dir) }

  it "refreshes from the providers and persists a snapshot" do
    path = File.join(dir, "cache", "models.json")
    allow(models).to receive(:refresh!)
    allow(models).to receive(:save_to_json).with(path)
    expect(described_class.run(path: path, logger: logger)).to be(true)
    expect(models).to have_received(:refresh!)
    expect(File.directory?(File.dirname(path))).to be(true)
    expect(log.string).to include("refreshed: 2 models")
  end

  it "falls back to the snapshot when the refresh fails" do
    path = File.join(dir, "models.json")
    File.write(path, "[]")
    allow(models).to receive(:refresh!).and_raise(RubyLLM::ServerError, "boom")
    allow(models).to receive(:load_from_json!).with(path)
    expect(described_class.run(path: path, logger: logger)).to be(false)
    expect(models).to have_received(:load_from_json!)
    expect(log.string).to include("loaded model registry snapshot")
  end

  it "keeps the bundled registry when there is no snapshot" do
    allow(models).to receive(:refresh!).and_raise(StandardError, "offline")
    expect(described_class.run(path: File.join(dir, "none.json"), logger: logger)).to be(false)
    expect(log.string).to include("using the bundled registry")
  end
end
