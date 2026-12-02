# typed: false
# frozen_string_literal: true

require "support/aws_service"

RSpec.describe Fleet::MCP::Aws do
  describe Fleet::MCP::Aws::Services do
    let(:keys) { described_class::Keys.new(access_key_id: "ASIA1", secret_access_key: "s3cret", session_token: "tok") }

    it "never prints the keys" do
      expect([keys.inspect, keys.to_s].uniq).to eq(["#<Fleet::MCP::Aws::Services::Keys [REDACTED]>"])
    end

    it "builds a client with the keys and region, an endpoint only when one is configured" do
      options = described_class.options(region: "eu-west-1", keys: keys, endpoint: nil)
      expect(options).not_to have_key(:endpoint)
      client = described_class::DEFAULT_CONNECT.call("autoscaling", options.merge(stub_responses: true))
      expect([client.class, client.config.region]).to eq([Aws::AutoScaling::Client, "eu-west-1"])
      expect(client.config.credentials.access_key_id).to eq("ASIA1")
      expect { described_class.client_class("s3") }
        .to raise_error(Fleet::MCP::Aws::Error, /\Aunknown AWS service s3 \(one of cloudwatch,/)
    end

    it "turns SDK errors into the server's, AWS's code kept" do
      expect { described_class.invoke("ec2.X") { raise Seahorse::Client::NetworkingError, StandardError.new("down") } }
        .to raise_error(Fleet::MCP::Aws::Error, "aws ec2.X: down")
      error = Aws::EC2::Errors.error_class("UnauthorizedOperation").new(nil, "nope")
      expect { described_class.invoke("ec2.Y") { raise error } }
        .to raise_error(an_instance_of(Fleet::MCP::Aws::ApiError)
          .and(having_attributes(code: "UnauthorizedOperation", message: "aws ec2.Y: UnauthorizedOperation: nope")))
    end

    it "keeps AWS's dotted error codes, which the SDK's error class names drop" do
      client = Aws::EC2::Client.new(stub_responses: true, region: "us-east-1")
      body = "<Response><Errors><Error><Code>InvalidInstanceID.NotFound</Code><Message>no i-1</Message></Error>" \
             "</Errors><RequestID>r</RequestID></Response>"
      client.stub_responses(:describe_instances, { status_code: 400, headers: {}, body: body })
      expect { described_class.invoke("ec2.DescribeInstances") { client.describe_instances } }
        .to raise_error(an_instance_of(Fleet::MCP::Aws::ApiError)
          .and(having_attributes(code: "InvalidInstanceID.NotFound",
                                 message: "aws ec2.DescribeInstances: InvalidInstanceID.NotFound: no i-1")))
      # A JSON error body, or an XML one whose code is not the one the SDK saw, leaves the SDK's.
      ecs = Aws::ECS::Client.new(stub_responses: true, region: "us-east-1")
      ecs.stub_responses(:list_services, { status_code: 400, headers: {},
                                           body: '{"__type":"ClusterNotFoundException","message":"none"}' })
      expect { described_class.invoke("ecs.ListServices") { ecs.list_services } }
        .to raise_error(Fleet::MCP::Aws::ApiError, "aws ecs.ListServices: ClusterNotFoundException: none")
      response = Seahorse::Client::Http::Response.new(body: StringIO.new("<Code>Other.Code</Code>"))
      other = Aws::EC2::Errors.error_class("Throttling")
                              .new(Seahorse::Client::RequestContext.new(http_response: response), "slow")
      expect { described_class.invoke("ec2.Z") { raise other } }
        .to raise_error(Fleet::MCP::Aws::ApiError, "aws ec2.Z: Throttling: slow")
    end
  end

  describe Fleet::MCP::Aws::Pins do
    it "reads ARN prefixes and tags, and refuses other shapes" do
      expect(described_class.from(nil).empty?).to be(true)
      pins = described_class.from({ "arn_prefixes" => "arn:aws:ec2:", "tags" => { "team" => :payments } })
      expect([pins.arn_prefixes, pins.tags]).to eq([["arn:aws:ec2:"], { "team" => "payments" }])
      expect(pins.describe).to eq("ARN prefixes arn:aws:ec2:; tags team=payments")
      expect(pins.allows?(nil, { "team" => "payments" })).to be(false)
      expect { described_class.from("x") }.to raise_error(Fleet::MCP::Aws::Error, /must be an object/)
      expect { described_class.from({ "tags" => ["a"] }) }
        .to raise_error(Fleet::MCP::Aws::Error, "resources.tags must be an object of tag => value")
    end
  end

  describe Fleet::MCP::Aws::Shape do
    it "prints times, structs and symbols plainly" do
      expect(described_class.time("later")).to eq("later")
      expect(described_class.plain(Struct.new(:at, :kind).new(Time.utc(2026, 1, 1), :a)))
        .to eq("at" => "2026-01-01T00:00:00Z", "kind" => "a")
    end

    it "caps text at a line boundary when there is one" do
      expect(described_class.cap("abcdef", 3)).to start_with("abc\n[truncated: 6 bytes")
      expect(described_class.cap("ab\ncd", 9)).to eq("ab\ncd")
      expect(described_class.cap("ab\ncdef", 5)).to start_with("ab\n[truncated")
    end
  end

  describe Fleet::MCP::Aws::Params do
    it "takes a timestamp as Unix seconds, a number or digits" do
      expect(described_class.timestamp(1_763_000_000, "p")).to eq(Time.utc(2025, 11, 13, 2, 13, 20))
      expect(described_class.timestamp("1763000000", "p")).to eq(Time.utc(2025, 11, 13, 2, 13, 20))
      expect { described_class.timestamp(nil, "p") }
        .to raise_error(Fleet::MCP::Aws::Error, "aws.call: p must be an ISO 8601 time or Unix seconds")
    end
  end
end
