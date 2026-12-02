# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/contracts"

module Fleet
  # The credentials one tool call runs with, by name (design §9.2, §10, §14), so an approval
  # request can say which credential the person is letting the call use. Pure, so the
  # workflow and the gateway's OpenAPPA authority agree:
  #
  # - a catalog (MCP) tool gets its server's binding for the tool's risk: a platform tool
  #   service's write binding for a write or destructive tool when it has one, otherwise the
  #   server's read binding (Contracts::McpServerSpec#credentials_for).
  # - the shell, scripts and builtins get none here (ADR-0011: the shell holds no
  #   credentials; a script's credentials are its own and never approval-gated).
  #
  # Names only, never values.
  module CallCredentials
    extend T::Sig

    # Operators that start a new pipeline segment, and a word with its quoting intact
    # (redirections like `2>&1` and `>&2` are words, not operators).
    OPERATOR = /\|\||&&|\|&|[|;&]/
    WORD = /(?:[<>]&?\d*|[^\s|;&'"<>]+|'[^']*'|"(?:\\.|[^"\\])*")+/
    TOKEN = /#{OPERATOR}|#{WORD}/
    ONLY_OPERATOR = /\A(?:#{OPERATOR})\z/

    # Splits `command` into pipeline segments (`a | b && c` => ["a", "b", "c"]), keeping the
    # author's quoting so policy regexes match what was written.
    sig { params(command: String).returns(T::Array[String]) }
    def self.segments(command)
      command.scan(TOKEN)
             .slice_when { |a, b| a.match?(ONLY_OPERATOR) || b.match?(ONLY_OPERATOR) }
             .map { |group| group.grep_v(ONLY_OPERATOR) }
             .reject(&:empty?)
             .map { |group| group.join(" ") }
    end

    # The credential names `call` runs with under `plan`.
    sig { params(plan: Contracts::RunPlan, call: Contracts::ToolCall).returns(T::Array[String]) }
    def self.for_call(plan, call)
      tool = plan.tools.find { |t| t.name == call.name }
      return [] if tool.nil? || tool.source != "mcp"

      plan.mcp_servers.find { |s| s.name == tool.server }&.credentials_for(tool.risk) || []
    end

    # `for_call` as one label for an approval request ("a, b"); nil when there are none.
    sig { params(plan: Contracts::RunPlan, call: Contracts::ToolCall).returns(T.nilable(String)) }
    def self.label(plan, call)
      names = for_call(plan, call)
      names.empty? ? nil : names.join(", ")
    end
  end
end
