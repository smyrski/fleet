# typed: strict
# frozen_string_literal: true

require "json"
require "sorbet-runtime"
require "fleet/contracts"
require "fleet/mcp/run_context"
require "fleet/mcp/github/client"
require "fleet/mcp/github/scope"
require "fleet/mcp/github/shape"

module Fleet
  module MCP
    module Github
      # The generic `request` tool (ADR-0011 §1): one REST call on the call's repository, for a
      # method and path the agent allowlists as its pinned `allow` constraint (path pattern
      # relative to the repository => methods):
      #
      #   - ref: github
      #     constraints:
      #       request: { allow: { "branches/*": [GET], "actions/runs/*/cancel": [POST] } }
      #
      # Without an allowlist the tool refuses every call. In a pattern `*` matches one path
      # segment and `**` (last) any rest, and the method `*` allows every method. GET runs with
      # the read binding's read-only token; any other method is a write: it runs once per
      # approval with the write binding, and only while the plan holds `request` for approval
      # (an agent that excepts it may only read through it). The answer is the JSON GitHub
      # returned, compacted and fenced as untrusted data.
      class Request
        extend T::Sig

        METHODS = %w[GET POST PATCH PUT DELETE].freeze
        BODY = %w[POST PATCH PUT].freeze
        SEGMENT = /\A[A-Za-z0-9_.~%@:+,=-]+\z/

        sig { params(scope: Scope).void }
        def initialize(scope)
          @scope = scope
        end

        sig { returns(String) }
        def call
          args = @scope.args
          method = args["method"].to_s.upcase
          METHODS.include?(method) || raise(Error, "github.request: method must be one of #{METHODS.join(', ')}")
          path = relative_path(args["path"])
          permit!(allowlist, method, path)
          query = args["query"].is_a?(Hash) ? args["query"].transform_values(&:to_s) : {}
          body = BODY.include?(method) ? args["body"] : nil
          return perform(@scope.client(risk: Contracts::Risk::READ), method, path, query, body) if method == "GET"

          unless @scope.approved_tool?
            raise RunContext::Refused, "github.request: #{method} is a write and this agent excepts request from " \
                                       "approval, so it may only GET"
          end
          @scope.write { |client| perform(client, method, path, query, body) }
        end

        private

        sig { returns(T::Hash[String, T::Array[String]]) }
        def allowlist
          raw = @scope.constraint("allow")
          if !raw.is_a?(Hash) || raw.empty?
            raise RunContext::Refused, "github.request is off for this agent: allowlist paths and methods under " \
                                       "its constraints (request: { allow: { \"<path pattern>\": [methods] } })"
          end

          raw.to_h { |pattern, methods| [pattern.to_s.delete_prefix("/"), Array(methods).map { |m| m.to_s.upcase }] }
        end

        # The path's segments, relative to the repository, checked: no `..`, query or fragment.
        sig { params(raw: T.untyped).returns(T::Array[String]) }
        def relative_path(raw)
          parts = raw.to_s.delete_prefix("/").delete_suffix("/").split("/")
          if parts.empty? || parts.any? { |p| p == "." || p == ".." || !SEGMENT.match?(p) }
            raise Error, "github.request: path must be relative to the repository (e.g. branches/main), " \
                         "not #{raw.to_s.inspect}"
          end

          parts
        end

        sig { params(allow: T::Hash[String, T::Array[String]], method: String, path: T::Array[String]).void }
        def permit!(allow, method, path)
          allowed = allow.any? do |pattern, methods|
            (methods.include?(method) || methods.include?("*")) && match?(pattern.split("/"), path)
          end
          return if allowed

          raise RunContext::Refused, "github.request: #{method} #{path.join('/')} is not in this agent's allowlist " \
                                     "(#{allow.map { |p, m| "#{p}: #{m.join('/')}" }.join('; ')})"
        end

        sig { params(pattern: T::Array[String], path: T::Array[String]).returns(T::Boolean) }
        def match?(pattern, path)
          return path.size >= pattern.size - 1 && match?(pattern[0...-1] || [], path.first(pattern.size - 1)) if
            pattern.last == "**"
          return false unless pattern.size == path.size

          pattern.zip(path).all? { |want, got| want == "*" || want == got }
        end

        sig do
          params(client: Client, method: String, path: T::Array[String], query: T::Hash[String, String],
                 body: T.untyped).returns(String)
        end
        def perform(client, method, path, query, body)
          answer = client.request(method, "#{@scope.repo_path}/#{path.join('/')}", params: query, body: body)
          text = answer == {} ? "(empty response)" : JSON.generate(answer)
          "#{method} #{path.join('/')}: #{Shape.untrusted('GitHub response', text)}"
        end
      end
    end
  end
end
