# typed: false
# frozen_string_literal: true

require "tmpdir"
require "fleet/dev/secrets"

RSpec.describe Fleet::Dev::Secrets do
  let(:dir) { Dir.mktmpdir("secrets") }
  let(:path) { File.join(dir, "nested", "secrets.json") }

  define_method(:stored) { JSON.parse(File.read(path)) }
  define_method(:write) do |content|
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
  end

  after { FileUtils.rm_rf(dir) }

  it "creates the file with every secret, readable by the owner only" do
    secrets = described_class.load_or_create(path)
    expect(File.stat(path).mode & 0o777).to eq(0o600)
    expect(stored).to eq(secrets.serialize)
    expect(secrets.secret_key_base).to match(/\A\h{128}\z/)
    expect(secrets.ui_password).to match(/\A[[:alnum:]]{20}\z/)
    expect(secrets.webhooks.keys).to eq(described_class::SOURCES)
    expect(secrets.webhook("api")).to match(/\Adev-api-\h{32}\z/)
  end

  it "keeps a complete file as it is" do
    first = described_class.load_or_create(path)
    allow(described_class).to receive(:save)
    expect(described_class.load_or_create(path).serialize).to eq(first.serialize)
    expect(described_class).not_to have_received(:save)
  end

  it "fills in and saves missing or empty values, keeping the rest" do
    write(JSON.generate("ui_password" => "kept", "secret_key_base" => "", "webhooks" => { "api" => "a" }))
    File.chmod(0o644, path)
    secrets = described_class.load_or_create(path)
    expect([secrets.ui_password, secrets.webhook("api")]).to eq(%w[kept a])
    expect(secrets.secret_key_base).not_to be_empty
    expect(secrets.webhook("queue")).to start_with("dev-queue-")
    expect(stored).to eq(secrets.serialize)
    expect(File.stat(path).mode & 0o777).to eq(0o600)
  end

  it "replaces webhooks that are not an object" do
    write(JSON.generate("webhooks" => ["x"]))
    expect(described_class.load_or_create(path).webhooks.keys).to eq(described_class::SOURCES)
  end

  it "refuses a file that is not JSON or not an object" do
    write("{nope")
    expect { described_class.load_or_create(path) }
      .to raise_error(Fleet::Dev::Error,
                      /\A#{Regexp.escape(path)} is not valid JSON \(.+\); delete it to start over\z/m)
    write("[1]")
    expect { described_class.load_or_create(path) }
      .to raise_error(Fleet::Dev::Error, "#{path} is not a JSON object; delete it to start over")
  end
end
