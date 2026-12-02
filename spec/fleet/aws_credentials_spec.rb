# typed: false
# frozen_string_literal: true

require "fleet/aws_credentials"

RSpec.describe Fleet::AwsCredentials do
  let(:static) { { "AWS_ACCESS_KEY_ID" => "AKID", "AWS_SECRET_ACCESS_KEY" => "secret", "AWS_SESSION_TOKEN" => "st" } }
  let(:irsa) do
    { "AWS_ROLE_ARN" => "arn:aws:iam::111122223333:role/fleet-brain",
      "AWS_WEB_IDENTITY_TOKEN_FILE" => "/var/run/secrets/eks.amazonaws.com/serviceaccount/token" }
  end
  let(:pod_identity) do
    { "AWS_CONTAINER_CREDENTIALS_FULL_URI" => "http://169.254.170.23/v1/credentials",
      "AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE" => "/var/run/secrets/pods.eks.amazonaws.com/token" }
  end

  define_method(:fetcher) { |env| described_class.fetcher_for(env, session_name: "fleet-brain-x") }

  it "prefers static keys, then web identity, then container credentials, like the AWS SDKs" do
    expect(fetcher(static.merge(irsa, pod_identity))).to be_a(Fleet::AwsCredentials::Static)
    expect(fetcher(irsa.merge(pod_identity))).to be_a(Fleet::AwsCredentials::WebIdentity)
    expect(fetcher(pod_identity)).to be_a(Fleet::AwsCredentials::Container)
    expect(fetcher({})).to be_nil
  end

  it "takes static keys only as a pair, with the optional session token" do
    expect(fetcher(static).fetch).to have_attributes(access_key_id: "AKID", secret_access_key: "secret",
                                                     session_token: "st", expires_at_ms: nil)
    expect(fetcher(static.merge("AWS_SECRET_ACCESS_KEY" => "")).class).to eq(NilClass)
    expect(fetcher(static).description).to eq("static keys (AWS_ACCESS_KEY_ID)")
    expect(fetcher(irsa.merge("AWS_ACCESS_KEY_ID" => "AKID"))).to be_a(Fleet::AwsCredentials::WebIdentity)
  end

  it "builds the web identity link from the IRSA variables, with session name, region and STS endpoint" do
    plain = fetcher(irsa)
    expect(plain).to have_attributes(session_name: "fleet-brain-x", role_arn: irsa["AWS_ROLE_ARN"])
    expect(plain.instance_variable_get(:@region)).to eq("us-east-1")
    expect(plain.instance_variable_get(:@endpoint)).to be_nil
    tuned = fetcher(irsa.merge("AWS_ROLE_SESSION_NAME" => "mine", "AWS_DEFAULT_REGION" => "eu-west-1",
                               "AWS_ENDPOINT_URL" => "http://all", "AWS_ENDPOINT_URL_STS" => "http://sts"))
    expect(tuned.session_name).to eq("mine")
    expect(tuned.instance_variable_get(:@region)).to eq("eu-west-1")
    expect(tuned.instance_variable_get(:@endpoint)).to eq("http://sts")
    expect(fetcher(irsa.merge("AWS_ENDPOINT_URL" => "http://all")).instance_variable_get(:@endpoint))
      .to eq("http://all")
    expect(fetcher(irsa.merge("AWS_WEB_IDENTITY_TOKEN_FILE" => nil))).to be_nil
  end

  it "wraps the first link in a refreshing Source without fetching" do
    source = described_class.resolve(irsa, session_name: "s")
    expect(source).to be_a(Fleet::AwsCredentials::Source)
    expect(source.description).to start_with("web identity (role arn:aws:iam::111122223333:role/fleet-brain")
    expect(source.expires_at_ms).to be_nil
    expect(described_class.resolve({}, session_name: "s")).to be_nil
  end

  it "prefers AWS_REGION over AWS_DEFAULT_REGION" do
    expect(described_class.region("AWS_REGION" => "us-west-2", "AWS_DEFAULT_REGION" => "eu-west-1")).to eq("us-west-2")
    expect(described_class.region({})).to be_nil
  end

  it "names the STS session after the component and host, within STS's character set and length" do
    expect(described_class.session_name("fleet-brain", hostname: "brain-7d9f/x y")).to eq("fleet-brain-brain-7d9f-x-y")
    expect(described_class.session_name("fleet-brain", hostname: "h" * 80).size).to eq(64)
    expect(described_class.session_name("fleet-brain")).to start_with("fleet-brain-")
  end

  it "converts times to epoch milliseconds in integers" do
    expect(described_class.epoch_ms(Time.at(1_767_225_600, 123_999, :usec))).to eq(1_767_225_600_123)
  end

  it "lists every variable that would give a process an AWS identity" do
    expect(described_class::IDENTITY_ENV).to include(*static.keys, *irsa.keys, *pod_identity.keys,
                                                     "AWS_CONTAINER_CREDENTIALS_RELATIVE_URI", "AWS_PROFILE")
  end
end
