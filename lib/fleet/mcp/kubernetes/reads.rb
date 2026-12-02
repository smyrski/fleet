# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/mcp/kubernetes/resources"
require "fleet/mcp/kubernetes/client"
require "fleet/mcp/kubernetes/shape"
require "fleet/mcp/kubernetes/columns"
require "fleet/mcp/kubernetes/pod_detail"
require "fleet/mcp/kubernetes/scope"

module Fleet
  module MCP
    module Kubernetes
      # The object reads: get, describe, events and pod_status. Every answer is shaped text
      # (Shape); none carries a Secret's values.
      class Reads
        extend T::Sig

        Obj = T.type_alias { T::Hash[String, T.untyped] }

        DEFAULT_LIMIT = 100
        DEFAULT_SINCE = "1h"
        OWNER_DEPTH = 5
        WORKLOADS = %w[deployments.apps statefulsets.apps daemonsets.apps].freeze
        POD_ROWS = 20

        sig { params(now: Time).void }
        def initialize(now:)
          @now = now
        end

        sig { params(scope: Scope).returns(String) }
        def get(scope)
          args = scope.args
          client = scope.client
          resource = scope.resolve(client, args["kind"], args["api_version"])
          namespace = scope.namespace(resource, all: args["all_namespaces"] == true)
          name = args["name"]&.to_s
          unless name.nil?
            return Shape.yaml(Shape.trim(client.get(resource.path(namespace: namespace, name: name)),
                                         secret: resource.secret?))
          end

          list = client.get(resource.path(namespace: namespace), selectors(args, DEFAULT_LIMIT))
          text = Columns.render(resource, items(list), @now, namespaces: resource.namespaced && namespace.nil?)
          more(list, text)
        end

        sig { params(scope: Scope).returns(String) }
        def describe(scope)
          args = scope.args
          client = scope.client
          resource = scope.resolve(client, args["kind"], args["api_version"])
          namespace = scope.namespace(resource)
          object = client.get(resource.path(namespace: namespace, name: args["name"].to_s))
          sections = [Shape.yaml(Shape.trim(object, secret: resource.secret?)).rstrip,
                      "Owner chain: #{owner_chain(client, object, namespace)}",
                      "Events:\n#{object_events(client, object, namespace)}"]
          sections.concat(workload(client, resource, object, namespace)) if WORKLOADS.include?(resource.canonical)
          sections.join("\n\n")
        end

        sig { params(scope: Scope).returns(String) }
        def events(scope)
          args = scope.args
          client = scope.client
          events = Resources.fetch("events")
          namespace = scope.namespace(events)
          since = @now - seconds(args["since"]&.to_s || DEFAULT_SINCE)
          list = client.get(events.path(namespace: namespace), { "fieldSelector" => event_fields(args) })
          recent = items(list).select { |e| (event_time(e) || @now) >= since }.sort_by { |e| event_time(e) || @now }
          table = event_rows(recent.last((args["limit"] || DEFAULT_LIMIT).to_i))
          table || "No #{'warning ' unless args['all'] == true}events since #{since.utc.iso8601}."
        end

        sig { params(scope: Scope).returns(String) }
        def pod_status(scope)
          args = scope.args
          client = scope.client
          pods = Resources.fetch("pods")
          namespace = scope.namespace(pods)
          name = args["name"]&.to_s
          found = if name.nil?
                    items(client.get(pods.path(namespace: namespace), selectors(args, 50)))
                  else
                    [client.get(pods.path(namespace: namespace, name: name))]
                  end
          return "No pods found." if found.empty?

          found.map { |pod| PodDetail.render(pod, @now) }.join("\n\n")
        end

        sig { params(list: Obj).returns(T::Array[Obj]) }
        def items(list)
          Array(list["items"]).grep(Hash)
        end

        # A count with a unit (s, m, h, d) in seconds.
        sig { params(text: String).returns(Integer) }
        def seconds(text)
          match = /\A(\d+)([smhd])\z/.match(text.strip)
          raise Error, "invalid duration #{text.inspect}; use e.g. 30m, 2h, 1d" if match.nil?

          Integer(match[1]) * { "s" => 1, "m" => 60, "h" => 3600, "d" => 86_400 }.fetch(match[2])
        end

        sig { params(args: Obj, default_limit: Integer).returns(T::Hash[String, T.untyped]) }
        def selectors(args, default_limit)
          { "labelSelector" => args["label_selector"], "fieldSelector" => args["field_selector"],
            "limit" => (args["limit"] || default_limit).to_i }
        end

        private

        sig { params(list: Obj, text: String).returns(String) }
        def more(list, text)
          return text if list.dig("metadata", "continue").to_s.empty?

          "#{text}\n[more objects exist: narrow with a selector or raise limit]"
        end

        # The events field selector: warnings unless `all`, and the object when one is named.
        sig { params(args: Obj).returns(T.nilable(String)) }
        def event_fields(args)
          fields = []
          fields << "type=Warning" unless args["all"] == true
          fields << "involvedObject.name=#{args['name']}" unless args["name"].nil?
          kind = args["kind"]&.to_s
          fields << "involvedObject.kind=#{Resources.known(kind)&.kind || kind}" unless kind.nil?
          fields.empty? ? nil : fields.join(",")
        end

        sig { params(event: Obj).returns(T.nilable(Time)) }
        def event_time(event)
          Shape.time(event["lastTimestamp"] || event["eventTime"] || event["firstTimestamp"] ||
                     event.dig("metadata", "creationTimestamp"))
        end

        sig { params(events: T::Array[Obj]).returns(T.nilable(String)) }
        def event_rows(events)
          return nil if events.empty?

          rows = events.map do |e|
            object = e["involvedObject"] || {}
            [Shape.age(event_time(e)&.iso8601, @now), e["type"], e["reason"],
             "#{object['kind'].to_s.downcase}/#{object['name']}", e["count"] || 1, Shape.message(e["message"])]
          end
          Shape.table(%w[LAST-SEEN TYPE REASON OBJECT COUNT MESSAGE], rows)
        end

        # "Pod/a <- ReplicaSet/b <- Deployment/c": the controlling owners, as far as they resolve.
        sig { params(client: Client, object: Obj, namespace: T.nilable(String)).returns(String) }
        def owner_chain(client, object, namespace)
          chain = ["#{object['kind']}/#{object.dig('metadata', 'name')}"]
          current = object
          OWNER_DEPTH.times do
            owner = Shape.controller(current)
            break if owner.nil?

            chain << "#{owner['kind']}/#{owner['name']}"
            resource = Resources.known(owner["kind"].to_s)
            break if resource.nil?

            current = client.get(resource.path(namespace: namespace, name: owner["name"].to_s))
          rescue ApiError
            chain << "(not found)"
            break
          end
          chain.join(" <- ")
        end

        sig { params(client: Client, object: Obj, namespace: T.nilable(String)).returns(String) }
        def object_events(client, object, namespace)
          list = client.get(Resources.fetch("events").path(namespace: namespace),
                            { "fieldSelector" => "involvedObject.uid=#{object.dig('metadata', 'uid')}" })
          recent = items(list).sort_by { |e| event_time(e) || @now }.last(POD_ROWS)
          event_rows(recent) || "<none>"
        end

        # A workload's ReplicaSets or revisions and its pods.
        sig do
          params(client: Client, resource: Resource, object: Obj, namespace: T.nilable(String))
            .returns(T::Array[String])
        end
        def workload(client, resource, object, namespace)
          selector = Shape.selector(object.dig("spec", "selector"))
          uid = object.dig("metadata", "uid")
          owned = if resource.canonical == "deployments.apps"
                    ["ReplicaSets:\n#{replica_sets(client, namespace, selector, uid)}"]
                  else
                    []
                  end
          pods = items(client.get(Resources.fetch("pods").path(namespace: namespace), { "labelSelector" => selector }))
          owned + ["Pods: #{pod_summary(pods)}\n#{Columns.render(Resources.fetch('pods'), pods.first(POD_ROWS), @now)}"]
        end

        sig do
          params(client: Client, namespace: T.nilable(String), selector: String, uid: T.untyped).returns(String)
        end
        def replica_sets(client, namespace, selector, uid)
          sets = items(client.get(Resources.fetch("replicasets").path(namespace: namespace),
                                  { "labelSelector" => selector })).select { |rs| Shape.owned_by?(rs, uid) }
          rows = sets.sort_by { |rs| revision(rs) }.map do |rs|
            [rs.dig("metadata", "name"), revision(rs), rs.dig("spec", "replicas").to_i,
             rs.dig("status", "readyReplicas").to_i, Shape.images(rs.dig("spec", "template"))]
          end
          rows.empty? ? "<none>" : Shape.table(%w[NAME REVISION DESIRED READY IMAGES], rows)
        end

        sig { params(replica_set: Obj).returns(Integer) }
        def revision(replica_set)
          replica_set.dig("metadata", "annotations", "deployment.kubernetes.io/revision").to_i
        end

        sig { params(pods: T::Array[Obj]).returns(String) }
        def pod_summary(pods)
          by_status = pods.map { |p| Columns.pod_status(p) }.tally.map { |status, n| "#{status} #{n}" }.join(", ")
          "#{pods.size} (#{by_status.empty? ? 'none' : by_status}); restarts #{pods.sum { |p| Columns.restarts(p) }}"
        end
      end
    end
  end
end
