# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/mcp/kubernetes/shape"
require "fleet/mcp/kubernetes/columns"

module Fleet
  module MCP
    module Kubernetes
      # pod_status's text for one pod: phase, readiness, restarts, the conditions that fail,
      # and each container's state and last termination (reason, exit code, when), e.g.
      #
      #   pod/checkout-7d9f uid=... node=node-b phase=Running status=CrashLoopBackOff ready=0/1 restarts=7 age=2d
      #     checkout: waiting CrashLoopBackOff: back-off 5m0s ...; ready=false; restarts=7; last terminated
      #     OOMKilled exit 137 at 2026-10-31T13:56:03Z
      module PodDetail
        extend T::Sig

        Obj = T.type_alias { T::Hash[String, T.untyped] }

        sig { params(pod: Obj, now: Time).returns(String) }
        def self.render(pod, now)
          meta = pod["metadata"] || {}
          status = pod["status"] || {}
          lines = ["pod/#{meta['name']} uid=#{meta['uid']} node=#{pod.dig('spec', 'nodeName') || '<none>'} " \
                   "phase=#{status['phase']} status=#{Columns.pod_status(pod)} ready=#{Columns.pod_ready(pod)} " \
                   "restarts=#{Columns.restarts(pod)} age=#{Shape.age(meta['creationTimestamp'], now)}"]
          lines.concat(failing(status))
          containers = Array(status["initContainerStatuses"]).map { |c| ["init:", c] } +
                       Array(status["containerStatuses"]).map { |c| ["", c] }
          containers.each { |prefix, c| lines << "  #{prefix}#{c['name']}: #{state(c)}" }
          lines.join("\n")
        end

        sig { params(status: Obj).returns(T::Array[String]) }
        def self.failing(status)
          Array(status["conditions"]).reject { |c| c["status"] == "True" }.map do |c|
            "  condition #{c['type']}=#{c['status']} #{c['reason']}: #{Shape.message(c['message'])}".rstrip
          end
        end

        sig { params(container: Obj).returns(String) }
        def self.state(container)
          state = container["state"] || {}
          waiting = state["waiting"]
          now = if state["running"]
                  "running since #{state.dig('running', 'startedAt')}"
                elsif waiting
                  message = waiting["message"]
                  "waiting #{waiting['reason']}#{": #{Shape.message(message)}" if message}"
                elsif state["terminated"]
                  terminated(state["terminated"])
                else
                  "state unknown"
                end
          last = container.dig("lastState", "terminated")
          text = "#{now}; ready=#{container['ready'] == true}; restarts=#{container['restartCount'].to_i}"
          last.nil? ? text : "#{text}; last #{terminated(last)}"
        end

        sig { params(terminated: Obj).returns(String) }
        def self.terminated(terminated)
          reason = terminated["reason"] || "Unknown"
          "terminated #{reason} exit #{terminated['exitCode']} at #{terminated['finishedAt']}"
        end
      end
    end
  end
end
