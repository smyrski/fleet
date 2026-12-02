# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/mcp/aws/services"
require "fleet/mcp/aws/shape"
require "fleet/mcp/aws/scope"

module Fleet
  module MCP
    module Aws
      # The `describe` tool: one compact row per resource of a kind, in the call's region.
      # Resources outside the agent's pinned resources (ARN prefixes, tags) are left out of a
      # listing and refused when named.
      class Describe
        extend T::Sig

        KINDS = %w[ec2_instances rds_instances ecs_services autoscaling_groups target_health].freeze
        DEFAULT_LIMIT = 50
        MAX_LIMIT = 200
        ECS_BATCH = 10

        # One resource: its row, ARN and tags.
        class Item < T::Struct
          const :name, String
          const :arn, T.nilable(String)
          const :tags, T::Hash[String, String]
          const :row, T::Array[T.untyped]
        end

        sig { params(scope: Scope).returns(String) }
        def call(scope)
          kind = scope.args["kind"].to_s
          raise Error, "aws.describe: kind must be one of #{KINDS.join(', ')}" unless KINDS.include?(kind)

          send(kind.to_sym, scope)
        end

        private

        sig { params(scope: Scope).returns(T::Array[String]) }
        def ids(scope)
          Array(scope.args["ids"]).map(&:to_s).reject(&:empty?)
        end

        sig { params(scope: Scope).returns(Integer) }
        def limit(scope)
          raw = scope.args["limit"]
          (raw.nil? ? DEFAULT_LIMIT : Integer(raw)).clamp(1, MAX_LIMIT)
        end

        # The rows inside the pins; a named resource outside them is refused.
        sig do
          params(scope: Scope, headers: T::Array[String], items: T::Array[Item], named: T::Boolean).returns(String)
        end
        def render(scope, headers, items, named)
          pins = scope.pins
          inside, outside = items.partition { |i| pins.allows?(i.arn, i.tags) }
          first = outside.first
          scope.permit_resource!(outside.map(&:name).join(", "), first.arn, first.tags) if named && !first.nil?
          text = Shape.table(headers, inside.first(limit(scope)).map(&:row))
          text += "\n(#{outside.size} not shown: outside this agent's resources)" unless outside.empty?
          text
        end

        sig { params(scope: Scope).returns(String) }
        def ec2_instances(scope)
          client = scope.client("ec2")
          wanted = ids(scope)
          params = if wanted.empty?
                     { max_results: limit(scope).clamp(5, 1000),
                       filters: scope.pins.tags.map { |k, v| { name: "tag:#{k}", values: [v] } } }
                   else
                     { instance_ids: wanted }
                   end
          answer = Services.invoke("ec2.DescribeInstances") { client.describe_instances(**params) }
          items = Array(answer.reservations).flat_map { |r| Array(r.instances) }.map { |i| ec2_item(scope, i) }
          render(scope, %w[ID NAME STATE TYPE AZ PRIVATE-IP LAUNCHED], items, !wanted.empty?)
        end

        sig { params(scope: Scope, instance: T.untyped).returns(Item) }
        def ec2_item(scope, instance)
          id = instance.instance_id.to_s
          tags = Shape.tags(instance.tags)
          Item.new(name: id, arn: scope.arn("ec2", "instance/#{id}"), tags: tags,
                   row: [id, tags["Name"], instance.state&.name, instance.instance_type,
                         instance.placement&.availability_zone, instance.private_ip_address, instance.launch_time])
        end

        sig { params(scope: Scope).returns(String) }
        def rds_instances(scope)
          client = scope.client("rds")
          wanted = ids(scope)
          raise Error, "aws.describe: rds_instances takes at most one id" if wanted.size > 1

          params = if wanted.empty?
                     { max_records: limit(scope).clamp(20, 100) }
                   else
                     { db_instance_identifier: wanted.first }
                   end
          answer = Services.invoke("rds.DescribeDBInstances") { client.describe_db_instances(**params) }
          items = Array(answer.db_instances).map { |d| rds_item(d) }
          render(scope, %w[ID STATUS CLASS ENGINE MULTI-AZ ENDPOINT STORAGE], items, !wanted.empty?)
        end

        sig { params(instance: T.untyped).returns(Item) }
        def rds_item(instance)
          id = instance.db_instance_identifier.to_s
          Item.new(name: id, arn: instance.db_instance_arn, tags: Shape.tags(instance.tag_list),
                   row: [id, instance.db_instance_status, instance.db_instance_class,
                         "#{instance.engine} #{instance.engine_version}", instance.multi_az ? "yes" : "no",
                         instance.endpoint&.address, "#{instance.allocated_storage}GiB"])
        end

        sig { params(scope: Scope).returns(String) }
        def ecs_services(scope)
          cluster = scope.args["cluster"].to_s
          raise Error, "aws.describe: ecs_services needs a cluster" if cluster.empty?

          client = scope.client("ecs")
          wanted = ids(scope)
          names = wanted.empty? ? list_services(client, cluster, limit(scope)) : wanted
          items = names.each_slice(ECS_BATCH).flat_map { |batch| ecs_batch(client, cluster, batch) }
                       .map { |s| ecs_item(s) }
          render(scope, %w[NAME STATUS DESIRED RUNNING PENDING LAUNCH TASK-DEF ROLLOUT], items, !wanted.empty?)
        end

        sig { params(client: T.untyped, cluster: String, limit: Integer).returns(T::Array[String]) }
        def list_services(client, cluster, limit)
          arns = T.let([], T::Array[String])
          token = T.let(nil, T.nilable(String))
          loop do
            params = T.let({ cluster: cluster, max_results: 100 }, T::Hash[Symbol, T.untyped])
            params[:next_token] = token unless token.nil?
            answer = Services.invoke("ecs.ListServices") { client.list_services(**params) }
            arns.concat(Array(answer.service_arns))
            token = answer.next_token
            break if token.to_s.empty? || arns.size >= limit
          end
          arns.first(limit)
        end

        sig { params(client: T.untyped, cluster: String, batch: T::Array[String]).returns(T::Array[T.untyped]) }
        def ecs_batch(client, cluster, batch)
          answer = Services.invoke("ecs.DescribeServices") do
            client.describe_services(cluster: cluster, services: batch, include: ["TAGS"])
          end
          failure = Array(answer.failures).first
          raise Error, "aws ecs.DescribeServices: #{failure.arn}: #{failure.reason}" unless failure.nil?

          Array(answer.services)
        end

        sig { params(service: T.untyped).returns(Item) }
        def ecs_item(service)
          deployments = Array(service.deployments)
          primary = deployments.find { |d| d.status == "PRIMARY" }
          rollout = primary.nil? ? nil : "#{primary.rollout_state} (#{deployments.size} deployments)"
          Item.new(name: service.service_name.to_s, arn: service.service_arn, tags: Shape.tags(service.tags),
                   row: [service.service_name, service.status, service.desired_count, service.running_count,
                         service.pending_count, service.launch_type, service.task_definition.to_s.split("/").last,
                         rollout])
        end

        sig { params(scope: Scope).returns(String) }
        def autoscaling_groups(scope)
          client = scope.client("autoscaling")
          wanted = ids(scope)
          params = T.let({ max_records: [limit(scope), 100].min }, T::Hash[Symbol, T.untyped])
          params[:auto_scaling_group_names] = wanted unless wanted.empty?
          answer = Services.invoke("autoscaling.DescribeAutoScalingGroups") do
            client.describe_auto_scaling_groups(**params)
          end
          items = Array(answer.auto_scaling_groups).map { |g| group_item(g) }
          render(scope, %w[NAME MIN DESIRED MAX IN-SERVICE HEALTH-CHECK AZS], items, !wanted.empty?)
        end

        sig { params(group: T.untyped).returns(Item) }
        def group_item(group)
          instances = Array(group.instances)
          in_service = instances.count { |i| i.lifecycle_state == "InService" }
          Item.new(name: group.auto_scaling_group_name.to_s, arn: group.auto_scaling_group_arn,
                   tags: Shape.tags(group.tags),
                   row: [group.auto_scaling_group_name, group.min_size, group.desired_capacity, group.max_size,
                         "#{in_service}/#{instances.size}", group.health_check_type,
                         Array(group.availability_zones).join(",")])
        end

        # Target health of one target group, named by `target_group` (an ARN or a name). The
        # group itself must be inside the pins.
        sig { params(scope: Scope).returns(String) }
        def target_health(scope)
          group = scope.args["target_group"].to_s
          raise Error, "aws.describe: target_health needs a target_group (ARN or name)" if group.empty?

          client = scope.client("elasticloadbalancingv2")
          arn = group.start_with?("arn:") ? group : group_arn(client, group)
          scope.permit_resource!("target group #{group}", arn, group_tags(scope, client, arn))
          answer = Services.invoke("elasticloadbalancingv2.DescribeTargetHealth") do
            client.describe_target_health(target_group_arn: arn)
          end
          rows = Array(answer.target_health_descriptions).first(limit(scope)).map { |d| target_row(d) }
          "target group #{arn}\n#{Shape.table(%w[TARGET PORT AZ STATE REASON DESCRIPTION], rows)}"
        end

        sig { params(description: T.untyped).returns(T::Array[T.untyped]) }
        def target_row(description)
          target = description.target
          health = description.target_health
          [target&.id, target&.port, target&.availability_zone, health&.state, health&.reason,
           Shape.cut(health&.description, 120)]
        end

        sig { params(client: T.untyped, name: String).returns(String) }
        def group_arn(client, name)
          answer = Services.invoke("elasticloadbalancingv2.DescribeTargetGroups") do
            client.describe_target_groups(names: [name])
          end
          Array(answer.target_groups).first&.target_group_arn ||
            raise(Error, "aws.describe: no target group #{name}")
        end

        # The group's tags, looked up only when the agent pins tags.
        sig { params(scope: Scope, client: T.untyped, arn: String).returns(T::Hash[String, String]) }
        def group_tags(scope, client, arn)
          return {} if scope.pins.tags.empty?

          answer = Services.invoke("elasticloadbalancingv2.DescribeTags") { client.describe_tags(resource_arns: [arn]) }
          Shape.tags(Array(answer.tag_descriptions).first&.tags)
        end
      end
    end
  end
end
