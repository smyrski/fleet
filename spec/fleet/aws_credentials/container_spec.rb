# typed: false
# frozen_string_literal: true

require "json"
require "tmpdir"
require "fleet/aws_credentials"

RSpec.describe Fleet::AwsCredentials::Container do
  let(:pod_identity) { "http://169.254.170.23/v1/credentials" }
  let(:body) do
    { "AccessKeyId" => "ASIAPOD", "SecretAccessKey" => "secret", "Token" => "token",
      "Expiration" => "2026-01-01T01:00:00.250Z" }
  end

  it "reads EKS Pod Identity credentials with the rotated token file as the authorization" do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "token"), "eks-token\n")
      stub = stub_request(:get, pod_identity).with(headers: { "Authorization" => "eks-token" })
                                             .to_return(status: 200, body: JSON.generate(body))
      fetcher = described_class.from_env("AWS_CONTAINER_CREDENTIALS_FULL_URI" => pod_identity,
                                         "AWS_CONTAINER_AUTHORIZATION_TOKEN" => "ignored",
                                         "AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE" => File.join(dir, "token"))
      expect(fetcher.fetch).to have_attributes(access_key_id: "ASIAPOD", secret_access_key: "secret",
                                               session_token: "token", expires_at_ms: 1_767_229_200_250)
      expect(stub).to have_been_requested
      expect(fetcher.description).to eq("container credentials (#{pod_identity})")
    end
  end

  it "reads ECS task credentials from the relative URI, with an inline token or none" do
    stub_request(:get, "http://169.254.170.2/v2/creds").to_return(body: JSON.generate(body.except("Expiration")))
    plain = described_class.from_env("AWS_CONTAINER_CREDENTIALS_RELATIVE_URI" => "/v2/creds")
    expect(plain.fetch).to have_attributes(access_key_id: "ASIAPOD", expires_at_ms: nil)
    stub_request(:get, "http://127.0.0.1:9911/creds").with(headers: { "Authorization" => "inline" })
                                                     .to_return(body: JSON.generate(body))
    inline = described_class.new(uri: "http://127.0.0.1:9911/creds", token: "inline")
    expect(inline.fetch.access_key_id).to eq("ASIAPOD")
  end

  it "is not configured without either URI" do
    expect(described_class.from_env({ "AWS_CONTAINER_CREDENTIALS_FULL_URI" => "" })).to be_nil
  end

  it "allows https anywhere but plain http only to loopback and the container endpoints" do
    stub_request(:get, "https://creds.example.com/x").to_return(body: JSON.generate(body))
    stub_request(:get, "http://localhost/x").to_return(body: JSON.generate(body))
    stub_request(:get, "http://[fd00:ec2::23]/x").to_return(body: JSON.generate(body))
    %w[https://creds.example.com/x http://localhost/x http://[fd00:ec2::23]/x].each do |uri|
      expect(described_class.new(uri: uri).fetch.access_key_id).to eq("ASIAPOD")
    end
    %w[http://10.0.0.5/x http://creds.example.com/x http://[::2]/x].each do |uri|
      expect { described_class.new(uri: uri).fetch }.to raise_error(Fleet::AwsCredentials::Error, /plain http/)
    end
    expect { described_class.new(uri: "ftp://127.0.0.1/x").fetch }
      .to raise_error(Fleet::AwsCredentials::Error, /not an http\(s\) URL/)
  end

  it "surfaces endpoint errors, malformed answers and unreadable token files" do
    stub_request(:get, pod_identity).to_return(status: 403, body: "denied")
    fetcher = described_class.new(uri: pod_identity)
    expect { fetcher.fetch }.to raise_error(Fleet::AwsCredentials::Error, /HTTP 403: denied/)
    stub_request(:get, pod_identity).to_return(body: JSON.generate(body.except("SecretAccessKey")))
    expect { fetcher.fetch }.to raise_error(Fleet::AwsCredentials::Error, /no AccessKeyId and SecretAccessKey/)
    stub_request(:get, pod_identity).to_return(body: "[]")
    expect { fetcher.fetch }.to raise_error(Fleet::AwsCredentials::Error, /no AccessKeyId and SecretAccessKey/)
    stub_request(:get, pod_identity).to_return(body: JSON.generate(body.merge("AccessKeyId" => "")))
    expect { fetcher.fetch }.to raise_error(Fleet::AwsCredentials::Error, /no AccessKeyId and SecretAccessKey/)
    stub_request(:get, pod_identity).to_timeout
    expect { fetcher.fetch }.to raise_error(Fleet::AwsCredentials::Error, /container credentials .*: Net::OpenTimeout/)
    missing = described_class.new(uri: pod_identity, token_file: "/nonexistent/token")
    expect { missing.fetch }.to raise_error(Fleet::AwsCredentials::Error, /cannot read the authorization token file/)
  end
end
