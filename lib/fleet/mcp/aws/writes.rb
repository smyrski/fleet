# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/mcp/aws/services"
require "fleet/mcp/aws/shape"
require "fleet/mcp/aws/scope"

module Fleet
  module MCP
    module Aws
      # `set_desired_capacity`: an Auto Scaling group's desired capacity, set to an absolute
      # number inside Scope#write (once per approval, with the write binding). Absolute, and
      # skipped when the group already has it, so running the call again changes nothing.
      class Writes
        extend T::Sig

        sig { params(scope: Scope).returns(String) }
        def desired_capacity(scope)
          name = scope.args["name"].to_s
          desired = Integer(scope.args["desired_capacity"])
          scope.write("autoscaling") do |client|
            group = fetch(client, name)
            scope.permit_resource!("Auto Scaling group #{name}", group.auto_scaling_group_arn, Shape.tags(group.tags))
            label = "Auto Scaling group #{name}"
            before = group.desired_capacity
            next "#{label} already has desired capacity #{desired}; nothing changed" if before == desired

            unless desired.between?(group.min_size, group.max_size)
              raise Error, "aws.set_desired_capacity: #{desired} is outside #{label}'s min #{group.min_size} and " \
                           "max #{group.max_size}"
            end
            Services.invoke("autoscaling.SetDesiredCapacity") do
              client.set_desired_capacity(auto_scaling_group_name: name, desired_capacity: desired,
                                          honor_cooldown: false)
            end
            "#{label} desired capacity set from #{before} to #{desired} (min #{group.min_size}, " \
              "max #{group.max_size})"
          end
        end

        private

        sig { params(client: T.untyped, name: String).returns(T.untyped) }
        def fetch(client, name)
          answer = Services.invoke("autoscaling.DescribeAutoScalingGroups") do
            client.describe_auto_scaling_groups(auto_scaling_group_names: [name])
          end
          Array(answer.auto_scaling_groups).first || raise(Error,
                                                           "aws.set_desired_capacity: no Auto Scaling group #{name}")
        end
      end
    end
  end
end
