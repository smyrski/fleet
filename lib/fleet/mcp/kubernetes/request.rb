# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/contracts"
require "fleet/mcp/run_context"
require "fleet/mcp/kubernetes/resources"
require "fleet/mcp/kubernetes/client"
require "fleet/mcp/kubernetes/shape"
require "fleet/mcp/kubernetes/scope"

module Fleet
  module MCP
    module Kubernetes
      # The generic `request` tool (ADR-0011 §1): one API call on a resource and verb the
      # agent allowlists, as its pinned `allow` constraint (resource => verbs):
      #
      #   - ref: kubernetes
      #     constraints:
      #       request: { allow: { configmaps: [get, list], horizontalpodautoscalers.autoscaling: [get, patch] } }
      #
      # Without an allowlist the tool refuses every call. Resource keys are plurals, or
      # plural.group for a non-core group (a known short name or Kind works too). `*` as a
      # verb allows every verb. get and list run with the read credential; any other verb is a
      # write: it runs once per approval with the write credential, and only while the plan
      # holds `request` for approval (an agent that excepts it may only read through it).
      # Answers are trimmed YAML, and a Secret's values are always redacted.
      class Request
        extend T::Sig

        Obj = T.type_alias { T::Hash[String, T.untyped] }

        READ_VERBS = %w[get list].freeze
        VERBS = %w[get list create update patch delete].freeze
        NAMED = %w[get update patch delete].freeze
        BODY = %w[create update patch].freeze

        sig { params(scope: Scope).returns(String) }
        def call(scope)
          args = scope.args
          verb = args["verb"].to_s
          VERBS.include?(verb) || raise(Error, "verb must be one of #{VERBS.join(', ')}")

          allow = allowlist(scope)
          permit!(allow, requested(args), verb)
          shape!(args, verb)
          return perform(scope, scope.client(risk: Contracts::Risk::READ), verb, allow) if READ_VERBS.include?(verb)

          unless scope.approved_tool?
            raise RunContext::Refused, "kubernetes.request: #{verb} is a write and this agent excepts request from " \
                                       "approval, so it may only get and list"
          end
          scope.write { |client| perform(scope, client, verb, allow) }
        end

        private

        sig { params(scope: Scope).returns(T::Hash[String, T::Array[String]]) }
        def allowlist(scope)
          raw = scope.constraint("allow")
          if !raw.is_a?(Hash) || raw.empty?
            raise RunContext::Refused, "kubernetes.request is off for this agent: allowlist resources and verbs " \
                                       "under its constraints (request: { allow: { <resource>: [verbs] } })"
          end

          raw.each_with_object({}) do |(resource, verbs), out|
            key = Resources.known(resource.to_s)&.canonical || resource.to_s.downcase
            out[key] = (out[key] || []) | Array(verbs).map(&:to_s)
          end
        end

        # The canonical name of the resource the call names, before any API call.
        sig { params(args: Obj).returns(String) }
        def requested(args)
          name = args["resource"].to_s
          raise Error, "resource is required" if name.empty?

          version = args["api_version"]&.to_s
          known = Resources.known(name)
          return known.canonical if !known.nil? && (version.nil? || version == known.api_version)
          raise Error, "unknown resource #{name}; give its plural and api_version (group/version)" if version.nil?

          group = version.include?("/") ? version.split("/", 2).first.to_s : ""
          group.empty? ? name.downcase : "#{name.downcase}.#{group}"
        end

        sig { params(allow: T::Hash[String, T::Array[String]], resource: String, verb: String).void }
        def permit!(allow, resource, verb)
          verbs = allow[resource] || []
          return if verbs.include?(verb) || verbs.include?("*")

          raise RunContext::Refused, "kubernetes.request: #{verb} on #{resource} is not in this agent's allowlist " \
                                     "(#{allow.map { |r, v| "#{r}: #{v.join('/')}" }.join('; ')})"
        end

        sig { params(args: Obj, verb: String).void }
        def shape!(args, verb)
          named = !args["name"].to_s.empty?
          raise Error, "#{verb} needs a name" if NAMED.include?(verb) && !named
          raise Error, "#{verb} takes no name" if %w[list create].include?(verb) && named
          raise Error, "#{verb} needs a body" if BODY.include?(verb) && args["body"].nil?
        end

        sig do
          params(scope: Scope, client: Client, verb: String, allow: T::Hash[String, T::Array[String]]).returns(String)
        end
        def perform(scope, client, verb, allow)
          args = scope.args
          resource = scope.resolve(client, args["resource"], args["api_version"])
          permit!(allow, resource.canonical, verb)
          namespace = scope.namespace(resource)
          check_body!(args["body"], namespace) if BODY.include?(verb)
          path = resource.path(namespace: namespace, name: args["name"]&.to_s, subresource: args["subresource"]&.to_s)
          Shape.yaml(Shape.trim(send_call(client, verb, path, args), secret: resource.secret?))
        end

        sig { params(client: Client, verb: String, path: String, args: Obj).returns(Obj) }
        def send_call(client, verb, path, args)
          body = args["body"]
          case verb
          when "get" then client.get(path)
          when "list" then client.get(path, { "labelSelector" => args["label_selector"],
                                              "fieldSelector" => args["field_selector"], "limit" => args["limit"] })
          when "create" then client.post(path, body)
          when "update" then client.put(path, body)
          when "patch" then client.patch(path, body, (args["patch_type"] || "merge").to_s)
          else client.delete(path)
          end
        end

        # A body may not name another namespace than the one the call runs in.
        sig { params(body: T.untyped, namespace: T.nilable(String)).void }
        def check_body!(body, namespace)
          named = body.is_a?(Hash) ? body.dig("metadata", "namespace") : nil
          return if named.nil? || named == namespace

          raise RunContext::Refused, "kubernetes.request: the body names namespace #{named}, the call runs in " \
                                     "#{namespace || 'no namespace'}"
        end
      end
    end
  end
end
