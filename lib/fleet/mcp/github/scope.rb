# typed: strict
# frozen_string_literal: true

require "json"
require "time"
require "sorbet-runtime"
require "fleet/contracts"
require "fleet/credential_rules"
require "fleet/mcp/run_context"
require "fleet/mcp/service_credentials"
require "fleet/mcp/github/client"

module Fleet
  module MCP
    module Github
      # One tool call as the run's plan allows it (ADR-0011 §3). The call is checked against
      # the plan (allowed tool, pinned and enum arguments), then against the agent's pins,
      # which are the server's and not one tool's (like PagerDuty's): a pin on any github tool
      # scopes every github tool to the union of the pinned values, so pinning `get_pr` alone
      # cannot leave `get_file` reading other repositories.
      #
      #   repo     every tool: the repository (owner/name) must be pinned, when any tool pins
      #            it, and among the `repos` of the credential the call runs with
      #   base     the branches create_pr may target and merge_pr may merge into (pins on those
      #            two tools; `compare` has its own `base`)
      #   labels   the labels create_issue and add_labels may set (pins on those two tools)
      #
      # The client runs with the credential the plan binds to the tool, minted by the broker
      # (read-only for a read call, RunContext#lease).
      class Scope
        extend T::Sig

        BASE_TOOLS = %w[create_pr merge_pr].freeze
        LABEL_TOOLS = %w[create_issue add_labels].freeze
        SEGMENT = /[^A-Za-z0-9_.-]/
        SINCE_MARGIN_SECONDS = 600

        sig { returns(String) }
        attr_reader :tool

        sig { returns(T::Hash[String, T.untyped]) }
        attr_reader :args

        sig { returns(RunContext) }
        attr_reader :context

        sig { params(context: RunContext, tool: String, args: T::Hash[T.untyped, T.untyped], api: String).void }
        def initialize(context:, tool:, args:, api:)
          @context = context
          @tool = tool
          @args = T.let(JSON.parse(JSON.generate(args)), T::Hash[String, T.untyped])
          @api = api
        end

        # Refuses a call outside the run's plan or the agent's repository pin.
        sig { void }
        def check!
          @context.check!(@tool, @args)
          repo
        end

        # The call's repository, `[owner, name]`, held to the pins.
        sig { returns([String, String]) }
        def repo
          full = @args["repo"].to_s
          match = CredentialRules::GITHUB_REPO.match(full)
          raise Error, "github.#{@tool}: repo must be owner/name, not #{full.inspect}" if match.nil?

          allowed = pinned("repo")
          unless allowed.nil? || allowed.any? { |r| r.casecmp?(full) }
            raise RunContext::Refused, "github.#{@tool}: repository #{full} is not one this agent may use " \
                                       "(pinned: #{allowed.join(', ')})"
          end
          [match[1].to_s, match[2].to_s]
        end

        # "/repos/<owner>/<name>": the prefix of every repository path.
        sig { returns(String) }
        def repo_path
          owner, name = repo
          "/repos/#{owner}/#{name}"
        end

        # The client for this call, with the credential of the call's binding. `risk` overrides
        # the tool's risk (a `request` GET reads with the read binding). The repository must be
        # one the credential's token covers.
        sig { params(risk: T.nilable(String)).returns(Client) }
        def client(risk: nil)
          covered!(risk)
          Client.new(token: @context.lease(@tool, @args, risk: risk).value, api: @api)
        end

        # A write's effect, at most once per approval (RunContext#once), with the write
        # binding's client.
        sig { params(block: T.proc.params(client: Client).returns(String)).returns(String) }
        def write(&block)
          @context.once(@tool, @args) { block.call(client) }
        end

        # Refuses a base branch outside the pinned ones.
        sig { params(branch: String).void }
        def base!(branch)
          allowed = pinned("base", BASE_TOOLS)
          return if allowed.nil? || allowed.include?(branch)

          raise RunContext::Refused, "github.#{@tool}: base branch #{branch} is not one this agent may target " \
                                     "(pinned: #{allowed.join(', ')})"
        end

        # Refuses labels outside the pinned ones.
        sig { params(labels: T::Array[String]).void }
        def labels!(labels)
          allowed = pinned("labels", LABEL_TOOLS)
          outside = allowed.nil? ? [] : labels - allowed
          return if outside.empty?

          raise RunContext::Refused, "github.#{@tool}: label #{outside.join(', ')} is not one this agent may set " \
                                     "(pinned: #{T.must(allowed).join(', ')})"
        end

        # The earliest time this run's own writes can carry (ISO 8601, UTC): the run's start
        # less SINCE_MARGIN_SECONDS for clock skew with GitHub, or nil when the run's start is
        # unknown. The writes' repeat checks look only at what changed since then.
        sig { returns(T.nilable(String)) }
        def since
          started = @context.started_at
          return nil if started.nil?

          (Time.iso8601(started) - SINCE_MARGIN_SECONDS).utc.iso8601
        rescue ArgumentError
          nil
        end

        # What a write leaves in the text it posts (a hidden HTML comment), naming the run and
        # tool call, so a re-run of the same call finds its own effect and does not act twice.
        sig { returns(String) }
        def marker
          "<!-- fleet:#{@context.run_id}/#{call_id!} -->"
        end

        # The branch create_pr commits to: one per run and tool call.
        sig { returns(String) }
        def branch
          "fleet/#{@context.run_id.gsub(SEGMENT, '-')}/#{call_id!.gsub(SEGMENT, '-')}"
        end

        # Whether the agent's plan holds this tool for a person's approval.
        sig { returns(T::Boolean) }
        def approved_tool?
          T.must(@context.tool_schema(@tool)).requires_approval
        end

        # The agent's pinned value of a constraint for this tool (`allow` for request).
        sig { params(name: String).returns(T.untyped) }
        def constraint(name)
          @context.constraints(@tool)[name]
        end

        private

        sig { returns(String) }
        def call_id!
          @context.call_id || raise(Error, "github.#{@tool} needs the tool call id (X-Fleet-Tool-Call)")
        end

        # The union of the values pinned for `name` (scalar pins, list constraints on the
        # parameter or its items) on `tools` of this server, or nil when none pins it.
        sig { params(name: String, tools: T.nilable(T::Array[String])).returns(T.nilable(T::Array[String])) }
        def pinned(name, tools = nil)
          schemas = @context.plan.tools.select do |t|
            t.server == @context.server && (tools.nil? || tools.include?(t.name.delete_prefix("github__")))
          end
          values = schemas.filter_map { |t| pins_of(t, name) }
          values.empty? ? nil : values.flatten.map(&:to_s).uniq
        end

        sig { params(tool: Contracts::ToolSchema, name: String).returns(T.nilable(T::Array[T.untyped])) }
        def pins_of(tool, name)
          return Array(tool.pinned_arguments[name]) if tool.pinned_arguments.key?(name)

          property = (tool.input_schema["properties"] || {})[name]
          return nil unless property.is_a?(Hash)

          items = property["items"]
          property["enum"] || (items.is_a?(Hash) ? items["enum"] : nil)
        end

        # Refuses a repository the call's credential does not cover, before asking GitHub.
        sig { params(risk: T.nilable(String)).void }
        def covered!(risk)
          full = @args["repo"].to_s
          @context.credentials_for(@tool, risk: risk).each do |name|
            spec = @context.plan.credentials.find { |c| c.name == name }
            next if spec.nil? || spec.repos.any? { |r| r.casecmp?(full) }

            raise RunContext::Refused, "github.#{@tool}: credential #{name} does not cover #{full} " \
                                       "(repos: #{spec.repos.join(', ')})"
          end
        end
      end
    end
  end
end
