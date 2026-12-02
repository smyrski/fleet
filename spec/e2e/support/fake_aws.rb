# typed: false
# frozen_string_literal: true

require "rack"
require "securerandom"
require "json"

module E2E
  module ToolServices
    # The few AWS operations the `aws` mount calls in spec/e2e/aws_tools_spec.rb, served from
    # the spec process (FLEET_AWS_ENDPOINTS points every service but STS here; STS is the
    # stack's fake STS, which Vault's AWS engine also assumes roles at):
    #
    #   CloudWatch (AWS JSON 1.0)        GetMetricData: one CPUUtilization series
    #   Auto Scaling (query protocol)    DescribeAutoScalingGroups, SetDesiredCapacity (the
    #                                    `checkout` group, 1..6, desired 2 until set),
    #                                    DescribeScalingActivities
    #
    # Only keys the fake STS issued open it (403 otherwise). Every request is recorded with the
    # access key, region and service of its SigV4 credential scope and its operation, so a spec
    # sees which leased credential signed what, where. Signatures are not checked.
    class FakeAws
      Call = Struct.new(:service, :region, :access_key_id, :operation, :params, keyword_init: true)
      SCOPE = %r{Credential=(?<key>[^/]+)/\d{8}/(?<region>[^/]+)/(?<service>[^/]+)/aws4_request}
      AUTOSCALING = "http://autoscaling.amazonaws.com/doc/2011-01-01/"
      ACCOUNT = "111122223333"
      GROUP_ARN = "arn:aws:autoscaling:us-east-1:#{ACCOUNT}:autoScalingGroup:6d4f:autoScalingGroupName/checkout".freeze
      NOW = Time.utc(2026, 11, 13, 12)

      def initialize(sts)
        @sts = sts
        @mutex = Mutex.new
        reset
      end

      def reset
        @mutex.synchronize do
          @calls = []
          @desired = 2
        end
      end

      def calls = @mutex.synchronize { @calls.dup }
      def desired = @mutex.synchronize { @desired }

      def call(env)
        request = Rack::Request.new(env)
        body = request.body&.read.to_s
        scope = SCOPE.match(env["HTTP_AUTHORIZATION"].to_s)
        target = env["HTTP_X_AMZ_TARGET"].to_s.split(".").last
        params = target ? JSON.parse(body) : Rack::Utils.parse_query(body)
        operation = target || params["Action"]
        @mutex.synchronize do
          @calls << Call.new(service: scope&.[](:service), region: scope&.[](:region), access_key_id: scope&.[](:key),
                             operation: operation, params: params)
        end
        return denied(target) if scope.nil? || @sts.role_of(scope[:key]).nil?

        target ? cloudwatch(operation) : autoscaling(operation, params)
      end

      private

      def denied(json)
        message = "The security token included in the request is invalid."
        return [403, json_headers, [JSON.generate("__type" => "UnrecognizedClientException", "message" => message)]] if
          json

        xml(403, "<ErrorResponse><Error><Type>Sender</Type><Code>InvalidClientTokenId</Code>" \
                 "<Message>#{message}</Message></Error><RequestId>#{SecureRandom.uuid}</RequestId></ErrorResponse>")
      end

      def cloudwatch(operation)
        data = case operation
               when "GetMetricData"
                 { "MetricDataResults" => [{ "Id" => "m", "Label" => "CPUUtilization", "StatusCode" => "Complete",
                                             "Timestamps" => [NOW.to_i - 120, NOW.to_i - 60],
                                             "Values" => [41.5, 87.25] }],
                   "Messages" => [] }
               else { "MetricAlarms" => [], "CompositeAlarms" => [] }
               end
        [200, json_headers, [JSON.generate(data)]]
      end

      def json_headers = { "content-type" => "application/x-amz-json-1.0" }

      def autoscaling(operation, params)
        case operation
        when "DescribeAutoScalingGroups" then query_ok(operation, "<AutoScalingGroups>#{group}</AutoScalingGroups>")
        when "SetDesiredCapacity"
          @mutex.synchronize { @desired = Integer(params.fetch("DesiredCapacity")) }
          query_ok(operation, nil)
        when "DescribeScalingActivities" then query_ok(operation, "<Activities>#{activity}</Activities>")
        else xml(400, "<ErrorResponse><Error><Type>Sender</Type><Code>InvalidAction</Code>" \
                      "<Message>fake-aws: #{operation}</Message></Error></ErrorResponse>")
        end
      end

      def group
        "<member><AutoScalingGroupName>checkout</AutoScalingGroupName>" \
          "<AutoScalingGroupARN>#{GROUP_ARN}</AutoScalingGroupARN><MinSize>1</MinSize><MaxSize>6</MaxSize>" \
          "<DesiredCapacity>#{desired}</DesiredCapacity><DefaultCooldown>300</DefaultCooldown>" \
          "<AvailabilityZones><member>us-east-1a</member><member>us-east-1b</member></AvailabilityZones>" \
          "<HealthCheckType>ELB</HealthCheckType><CreatedTime>2026-11-01T00:00:00Z</CreatedTime>" \
          "<Instances><member><InstanceId>i-0a1</InstanceId><AvailabilityZone>us-east-1a</AvailabilityZone>" \
          "<LifecycleState>InService</LifecycleState><HealthStatus>Healthy</HealthStatus>" \
          "<ProtectedFromScaleIn>false</ProtectedFromScaleIn></member></Instances>" \
          "<Tags><member><Key>team</Key><Value>payments</Value><ResourceId>checkout</ResourceId>" \
          "<ResourceType>auto-scaling-group</ResourceType><PropagateAtLaunch>true</PropagateAtLaunch></member>" \
          "</Tags></member>"
      end

      def activity
        "<member><ActivityId>a-1</ActivityId><AutoScalingGroupName>checkout</AutoScalingGroupName>" \
          "<Cause>e2e scaling activity</Cause><StartTime>2026-11-13T11:30:00Z</StartTime>" \
          "<StatusCode>Successful</StatusCode><Progress>100</Progress></member>"
      end

      def query_ok(operation, result)
        inner = result.nil? ? "" : "<#{operation}Result>#{result}</#{operation}Result>"
        xml(200, "<#{operation}Response xmlns=\"#{AUTOSCALING}\">#{inner}" \
                 "<ResponseMetadata><RequestId>#{SecureRandom.uuid}</RequestId></ResponseMetadata>" \
                 "</#{operation}Response>")
      end

      def xml(status, body) = [status, { "content-type" => "text/xml" }, [body]]
    end
  end
end
