# typed: strict
# frozen_string_literal: true

require "erb"
require "sorbet-runtime"

module Fleet
  module MCP
    module Kubernetes
      # Raised for a call the server refuses or an API answer it cannot use; the tool answers
      # it as a tool error.
      class Error < StandardError; end

      # One API resource: where it lives and whether it is namespaced.
      class Resource < T::Struct
        extend T::Sig

        const :group, String # "" for the core group
        const :version, String
        const :plural, String
        const :kind, String
        const :namespaced, T::Boolean

        # Object and namespace names: DNS subdomains (nodes and some objects carry dots and
        # colons). Anything else could change the request path, so it is refused.
        NAME = /\A[A-Za-z0-9](?:[A-Za-z0-9._:-]{0,251}[A-Za-z0-9])?\z/

        sig { returns(String) }
        def api_version
          group.empty? ? version : "#{group}/#{version}"
        end

        # `plural` for the core group, `plural.group` otherwise (as RBAC and kubectl name it).
        sig { returns(String) }
        def canonical
          group.empty? ? plural : "#{plural}.#{group}"
        end

        sig { returns(T::Boolean) }
        def secret?
          group.empty? && plural == "secrets"
        end

        sig do
          params(namespace: T.nilable(String), name: T.nilable(String), subresource: T.nilable(String)).returns(String)
        end
        def path(namespace: nil, name: nil, subresource: nil)
          parts = [group.empty? ? "/api/#{version}" : "/apis/#{group}/#{version}"]
          parts << "namespaces/#{Resource.segment(namespace)}" if namespaced && namespace
          parts << plural
          parts << Resource.segment(name) if name
          parts << Resource.segment(subresource) if subresource
          parts.join("/")
        end

        sig { params(value: String).returns(String) }
        def self.segment(value)
          raise Error, "invalid name #{value.inspect}" unless NAME.match?(value)

          ERB::Util.url_encode(value)
        end
      end

      # The resources the server knows by name: plural, singular, short names and Kind all
      # resolve. Any other resource is found through API discovery from its `api_version`.
      module Resources
        extend T::Sig

        # group, version, plural, Kind, namespaced, short names
        TABLE = T.let([
          ["", "v1", "pods", "Pod", true, %w[po]],
          ["", "v1", "services", "Service", true, %w[svc]],
          ["", "v1", "configmaps", "ConfigMap", true, %w[cm]],
          ["", "v1", "secrets", "Secret", true, []],
          ["", "v1", "events", "Event", true, %w[ev]],
          ["", "v1", "endpoints", "Endpoints", true, %w[ep]],
          ["", "v1", "serviceaccounts", "ServiceAccount", true, %w[sa]],
          ["", "v1", "persistentvolumeclaims", "PersistentVolumeClaim", true, %w[pvc]],
          ["", "v1", "resourcequotas", "ResourceQuota", true, %w[quota]],
          ["", "v1", "limitranges", "LimitRange", true, %w[limits]],
          ["", "v1", "replicationcontrollers", "ReplicationController", true, %w[rc]],
          ["", "v1", "namespaces", "Namespace", false, %w[ns]],
          ["", "v1", "nodes", "Node", false, %w[no]],
          ["", "v1", "persistentvolumes", "PersistentVolume", false, %w[pv]],
          ["apps", "v1", "deployments", "Deployment", true, %w[deploy]],
          ["apps", "v1", "replicasets", "ReplicaSet", true, %w[rs]],
          ["apps", "v1", "statefulsets", "StatefulSet", true, %w[sts]],
          ["apps", "v1", "daemonsets", "DaemonSet", true, %w[ds]],
          ["apps", "v1", "controllerrevisions", "ControllerRevision", true, []],
          ["batch", "v1", "jobs", "Job", true, []],
          ["batch", "v1", "cronjobs", "CronJob", true, %w[cj]],
          ["autoscaling", "v2", "horizontalpodautoscalers", "HorizontalPodAutoscaler", true, %w[hpa]],
          ["policy", "v1", "poddisruptionbudgets", "PodDisruptionBudget", true, %w[pdb]],
          ["networking.k8s.io", "v1", "ingresses", "Ingress", true, %w[ing]],
          ["networking.k8s.io", "v1", "networkpolicies", "NetworkPolicy", true, %w[netpol]],
          ["storage.k8s.io", "v1", "storageclasses", "StorageClass", false, %w[sc]],
          ["rbac.authorization.k8s.io", "v1", "roles", "Role", true, []],
          ["rbac.authorization.k8s.io", "v1", "rolebindings", "RoleBinding", true, []],
          ["rbac.authorization.k8s.io", "v1", "clusterroles", "ClusterRole", false, []],
          ["rbac.authorization.k8s.io", "v1", "clusterrolebindings", "ClusterRoleBinding", false, []]
        ].map do |row|
          group, version, plural, kind, namespaced, short = row
          [Resource.new(group: group, version: version, plural: plural, kind: kind, namespaced: namespaced), short]
        end.freeze, T::Array[[Resource, T::Array[String]]])

        INDEX = T.let(TABLE.each_with_object({}) do |(resource, short), index|
          names = [resource.plural, resource.kind.downcase, resource.plural.delete_suffix("s"), resource.canonical]
          (names + short).each { |n| index[n] ||= resource }
        end.freeze, T::Hash[String, Resource])

        sig { params(name: String).returns(T.nilable(Resource)) }
        def self.known(name)
          INDEX[name.downcase]
        end

        sig { params(name: String).returns(Resource) }
        def self.fetch(name)
          known(name) || raise(Error, "unknown kind #{name}")
        end

        # The resource for a group/version's discovery document (GET /apis/<gv> or /api/v1),
        # matched by plural, singular, Kind or short name; subresources ("pods/log") never match.
        sig do
          params(api_version: String, name: String, discovery: T::Hash[String, T.untyped]).returns(T.nilable(Resource))
        end
        def self.discovered(api_version, name, discovery)
          group, version = api_version.include?("/") ? api_version.split("/", 2) : ["", api_version]
          wanted = name.downcase
          entry = Array(discovery["resources"]).find do |r|
            next false if r["name"].to_s.include?("/")

            names = [r["name"], r["singularName"], r["kind"].to_s.downcase, *Array(r["shortNames"])]
            names.compact.map(&:to_s).include?(wanted)
          end
          return nil if entry.nil?

          Resource.new(group: group.to_s, version: version.to_s, plural: entry["name"].to_s, kind: entry["kind"].to_s,
                       namespaced: entry["namespaced"] == true)
        end
      end
    end
  end
end
