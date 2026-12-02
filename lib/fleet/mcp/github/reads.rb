# typed: strict
# frozen_string_literal: true

require "uri"
require "sorbet-runtime"
require "fleet/mcp/github/client"
require "fleet/mcp/github/scope"
require "fleet/mcp/github/shape"
require "fleet/mcp/github/format"

module Fleet
  module MCP
    module Github
      # The read tools, with the read binding's read-only token: PullReads, RepoReads and
      # ActivityReads, one method per tool. Rows are compact, lists are bounded, and text
      # written by people (descriptions, bodies, comments, patches, file contents, check
      # output) is trimmed and fenced as untrusted data (Shape.untrusted).
      class Reads
        extend T::Sig

        Obj = T.type_alias { T::Hash[String, T.untyped] }

        BODY_MAX = 4_000

        sig { params(scope: Scope).void }
        def initialize(scope)
          @scope = scope
          @args = T.let(scope.args, Obj)
        end

        private

        sig { returns(Integer) }
        def number
          Integer(@args["number"])
        rescue ArgumentError, TypeError
          raise Error, "github.#{@scope.tool}: number must be an integer"
        end

        sig { params(default: Integer, max: Integer).returns(Integer) }
        def limit(default, max = 100)
          Integer(@args["limit"] || default).clamp(1, max)
        end

        sig { params(value: T.untyped).returns(Obj) }
        def object(value)
          raise Error, "github.#{@scope.tool}: GitHub returned #{value.class}, not an object" unless value.is_a?(Hash)

          value
        end

        # A list answer's objects.
        sig { params(value: T.untyped).returns(T::Array[Obj]) }
        def rows(value)
          Array(value).grep(Hash)
        end

        sig { params(name: String).returns(String) }
        def ref!(name)
          ref = @args[name].to_s
          raise Error, "github.#{@scope.tool}: #{name} is required" if ref.empty?

          ref
        end

        # A ref or name in a path (a branch may contain slashes, which GitHub accepts as they are).
        sig { params(value: String).returns(String) }
        def escape(value)
          URI.encode_www_form_component(value).gsub("+", "%20").gsub("%2F", "/")
        end
      end
    end
  end
end

require "fleet/mcp/github/pull_reads"
require "fleet/mcp/github/repo_reads"
require "fleet/mcp/github/activity_reads"
