# typed: false
# frozen_string_literal: true

require "rack"
require "tmpdir"
require "fleet/aws_credentials"
require "fleet/testing/fake_sts"

RSpec.describe Fleet::AwsCredentials::WebIdentity do
  let(:now) { 1_767_225_600_000 }
  let(:sts) { Fleet::Testing::FakeSts::App.new(token: "jwt-1", duration_ms: 3_600_000, clock: -> { now }) }
  let(:dir) { Dir.mktmpdir }
  let(:token_file) { File.join(dir, "token") }
  let(:role) { "arn:aws:iam::111122223333:role/fleet-brain" }

  before do
    File.write(token_file, "jwt-1\n")
    stub_request(:any, %r{\Ahttp://sts\.fake\.test}).to_rack(sts)
  end

  after { FileUtils.remove_entry(dir) }

  define_method(:fetcher) do |endpoint: "http://sts.fake.test"|
    described_class.new(role_arn: role, token_file: token_file, session_name: "fleet-brain-pod",
                        region: "eu-west-1", endpoint: endpoint)
  end

  it "assumes the role with the token from the file and returns the role's credentials" do
    issued = fetcher.fetch
    expect(issued).to have_attributes(access_key_id: "ASIAFAKE000000000001", expires_at_ms: now + 3_600_000)
    expect(issued.secret_access_key).to match(/\A\h{40}\z/)
    expect(issued.session_token).to start_with("fake-session-ASIAFAKE000000000001")
    expect(sts.calls.first).to include("role_arn" => role, "role_session_name" => "fleet-brain-pod",
                                       "status" => 200)
  end

  it "re-reads the token file on every fetch, because the kubelet rotates it" do
    source = fetcher
    source.fetch
    File.write(token_file, "jwt-2")
    expect { source.fetch }.to raise_error(Fleet::AwsCredentials::Error, /InvalidIdentityToken/)
    expect(sts.calls.map { |c| c["status"] }).to eq([200, 400])
  end

  it "names the role, the token file and STS's answer when the role cannot be assumed" do
    File.write(token_file, "stolen")
    expect { fetcher.fetch }.to raise_error(
      Fleet::AwsCredentials::Error,
      "web identity (role #{role}, token file #{token_file}): STS AssumeRoleWithWebIdentity failed: " \
      "Aws::STS::Errors::InvalidIdentityToken: The web identity token is not valid"
    )
  end

  it "says so when the token file is missing or empty" do
    File.write(token_file, " \n")
    expect { fetcher.fetch }.to raise_error(Fleet::AwsCredentials::Error, /the token file is empty/)
    File.delete(token_file)
    expect { fetcher.fetch }.to raise_error(Fleet::AwsCredentials::Error, /cannot read the token file: No such file/)
  end

  it "uses STS's regional endpoint when none is configured" do
    stub_request(:post, "https://sts.eu-west-1.amazonaws.com/").to_rack(sts)
    expect(fetcher(endpoint: nil).fetch.access_key_id).to eq("ASIAFAKE000000000001")
    expect(fetcher.role_arn).to eq(role)
    expect(fetcher.session_name).to eq("fleet-brain-pod")
  end
end
