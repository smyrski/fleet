# typed: false
# frozen_string_literal: true

require "json"
require "net/http"
require "aws-sdk-core"
require "aws-sdk-autoscaling"
require "aws-sdk-cloudwatch"
require "aws-sdk-ec2"
require "aws-sdk-ecs"
require "aws-sdk-elasticloadbalancingv2"
require "aws-sdk-rds"
require_relative "aws_emulator"

module E2E
  module AwsEmulator
    # Real resources in the emulator for spec/e2e/aws_emulator_spec.rb, created through the AWS
    # SDK as account ACCOUNT (Floci reads the account from a 12-digit access key id). Names
    # carry a suffix, so a kept stack (FLEET_E2E_KEEP=1) can run the spec again.
    #
    # - IAM roles e2e-awsemu-ro and e2e-awsemu-rw, which dev Vault's AWS engine assumes.
    # - EC2: instance web-<suffix> (team=payments) and other-<suffix> (team=other).
    # - Auto Scaling group checkout-<suffix>: min 1, max 6, desired 2, team=payments.
    # - CloudWatch: two AWS/EC2 CPUUtilization datapoints for the group, 41.5 ten minutes ago
    #   and 87.25 five minutes ago, and alarm e2e-<suffix>-cpu-high set to ALARM.
    # - ELBv2 target group co-<suffix> (team=payments) with the web instance on port 8080.
    # - ECS cluster prod-<suffix> with services web (team=payments) and batch (team=other).
    # - RDS (metadata only) orders-<suffix> (team=payments) and audit-<suffix> (team=other).
    class Seed
      ROLES = %w[e2e-awsemu-ro e2e-awsemu-rw].freeze
      SECRET = "e2e-floci-root-secret"
      IMAGE = "ami-0e2e0000000000001"
      PAYMENTS = [{ key: "team", value: "payments" }].freeze
      OTHER = [{ key: "team", value: "other" }].freeze

      attr_reader :suffix, :now, :web_instance, :other_instance, :target_group_arn

      def initialize(url, suffix:, now: Time.now.utc)
        @url = url
        @suffix = suffix
        @now = Time.at(now.to_i - (now.to_i % 60)).utc
      end

      def options = { region: "us-east-1", endpoint: @url, credentials: ::Aws::Credentials.new(ACCOUNT, SECRET) }
      def client(klass) = klass.new(**options)
      def group = "checkout-#{suffix}"
      def cluster = "prod-#{suffix}"
      def target_group = "co-#{suffix}"
      def alarm = "e2e-#{suffix}-cpu-high"
      def db = "orders-#{suffix}"
      # The two CPUUtilization datapoints: [time, value].
      def points = [[Time.at(now.to_i - 600).utc, 41.5], [Time.at(now.to_i - 300).utc, 87.25]]

      def all!
        roles!
        instances!
        group!
        metrics!
        target_group!
        ecs!
        rds!
        self
      end

      # The roles, once per emulator (CreateRole of an existing role answers EntityAlreadyExists).
      def roles!
        trust = JSON.generate("Version" => "2012-10-17", "Statement" => [{ "Effect" => "Allow",
                                                                           "Principal" => { "AWS" => "*" },
                                                                           "Action" => "sts:AssumeRole" }])
        ROLES.each do |name|
          status, body = iam("CreateRole", "RoleName" => name, "AssumeRolePolicyDocument" => trust)
          next if status == 200 || body.include?("EntityAlreadyExists")

          raise Error, "iam CreateRole #{name}: #{status} #{body}"
        end
      end

      def instances!
        ec2 = client(::Aws::EC2::Client)
        launch = lambda do |name, tags|
          ec2.run_instances(image_id: IMAGE, instance_type: "t3.micro", min_count: 1, max_count: 1,
                            tag_specifications: [{ resource_type: "instance",
                                                   tags: [{ key: "Name", value: name }, *tags] }])
             .instances.first.instance_id
        end
        @web_instance = launch.call("web-#{suffix}", PAYMENTS)
        @other_instance = launch.call("other-#{suffix}", OTHER)
      end

      def group!
        client(::Aws::EC2::Client).create_launch_template(
          launch_template_name: "lt-#{suffix}", launch_template_data: { image_id: IMAGE, instance_type: "t3.micro" }
        )
        client(::Aws::AutoScaling::Client).create_auto_scaling_group(
          auto_scaling_group_name: group, min_size: 1, max_size: 6, desired_capacity: 2,
          availability_zones: %w[us-east-1a us-east-1b], launch_template: { launch_template_name: "lt-#{suffix}" },
          tags: [{ key: "team", value: "payments", propagate_at_launch: true }]
        )
      end

      def metrics!
        cloudwatch = client(::Aws::CloudWatch::Client)
        dimensions = [{ name: "AutoScalingGroupName", value: group }]
        cloudwatch.put_metric_data(namespace: "AWS/EC2", metric_data: points.map do |time, value|
          { metric_name: "CPUUtilization", dimensions: dimensions, timestamp: time, value: value, unit: "Percent" }
        end)
        cloudwatch.put_metric_alarm(alarm_name: alarm, namespace: "AWS/EC2", metric_name: "CPUUtilization",
                                    dimensions: dimensions, statistic: "Average", period: 300, evaluation_periods: 2,
                                    threshold: 80, comparison_operator: "GreaterThanOrEqualToThreshold")
        cloudwatch.set_alarm_state(alarm_name: alarm, state_value: "ALARM", state_reason: "e2e: CPU at 87.25")
      end

      def target_group!
        elb = client(::Aws::ElasticLoadBalancingV2::Client)
        vpc = client(::Aws::EC2::Client).describe_vpcs.vpcs.first.vpc_id
        @target_group_arn = elb.create_target_group(name: target_group, protocol: "HTTP", port: 80, vpc_id: vpc,
                                                    target_type: "instance", tags: PAYMENTS)
                               .target_groups.first.target_group_arn
        elb.register_targets(target_group_arn: @target_group_arn, targets: [{ id: web_instance, port: 8080 }])
      end

      def ecs!
        ecs = client(::Aws::ECS::Client)
        ecs.create_cluster(cluster_name: cluster)
        ecs.register_task_definition(family: "app-#{suffix}",
                                     container_definitions: [{ name: "app", image: "nginx", memory: 128 }])
        { "web" => PAYMENTS, "batch" => OTHER }.each do |name, tags|
          ecs.create_service(cluster: cluster, service_name: name, task_definition: "app-#{suffix}",
                             desired_count: 2, tags: tags)
        end
      end

      def rds!
        rds = client(::Aws::RDS::Client)
        { db => PAYMENTS, "audit-#{suffix}" => OTHER }.each do |id, tags|
          rds.create_db_instance(db_instance_identifier: id, db_instance_class: "db.t3.micro", engine: "postgres",
                                 master_username: "e2e", master_user_password: "e2e-not-a-secret",
                                 allocated_storage: 20, tags: tags)
        end
      end

      private

      # An IAM query call (the bundle has no aws-sdk-iam), signed with the seeding keys.
      def iam(action, params)
        body = URI.encode_www_form(params.merge("Action" => action, "Version" => "2010-05-08"))
        headers = { "content-type" => "application/x-www-form-urlencoded" }
        signer = ::Aws::Sigv4::Signer.new(service: "iam", region: "us-east-1", access_key_id: ACCOUNT,
                                          secret_access_key: SECRET)
        signed = signer.sign_request(http_method: "POST", url: "#{@url}/", headers: headers, body: body)
        uri = URI("#{@url}/")
        request = Net::HTTP::Post.new(uri, headers.merge(signed.headers))
        request.body = body
        response = Net::HTTP.start(uri.host, uri.port) { |http| http.request(request) }
        [Integer(response.code), response.body.to_s]
      end
    end
  end
end
