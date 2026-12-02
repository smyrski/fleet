# typed: strict
# frozen_string_literal: true

require "openssl"
require "sorbet-runtime"
require "fleet/contracts"

module Fleet
  # How Fleet names things to the OpenAPPA runtime (ADR-0008, verified against OpenAPPA
  # v0.38.1; see the ADR's appendix for the upstream file references). Shared by the
  # policy generator (controller), the hook client (sandbox) and the authority endpoint
  # (gateway), so the three agree on every spelling.
  #
  # Tools. A served runtime speaks one adapter's wire. Fleet uses the `kagent` adapter
  # (`appa runtime --adapter kagent`): it is the one whose host owns the review channel,
  # and its raw tool grammar fits Fleet's tools exactly
  # (appa-adapter-kagent/src/lib.rs `identify_tool`):
  #
  #   Fleet tool                     hook `tool` (raw)        policy name (canonical)
  #   loki__query    (mcp, loki)     mcp:loki/query           mcp/loki/query
  #   scripts__x     (scripts)       mcp:scripts/x            mcp/scripts/x
  #   shell, ask_human (built-ins)   builtin:shell            host/kagent/shell
  #   execute_remedy_plan (appa)     appa:execute_remedy_plan (none: the runtime's own)
  #
  # Run identity. The authority consult carries no session, call or label
  # (appa-runtime/src/consult.rs header), so the runtime cannot tell the gateway which
  # run asks. The policy therefore binds every authority to a relay the sandbox worker
  # serves on the run's own loopback (`http://127.0.0.1:18788/appa/authority`, no
  # `token_env`; plain HTTP is allowed only to loopback: appa-runtime/src/config.rs
  # `validated_url`). The relay forwards the consult unchanged to the gateway with the
  # run's bearer token, `<run id>.<hex HMAC-SHA256(appa secret, run id)>`, which the
  # sandbox worker gets in FLEET_APPA_AUTHORITY_TOKEN; the gateway recovers and verifies
  # the run from it (Fleet::Sandbox::Appa::Relay, Fleet::Gateway::Auth#run_from_bearer).
  #
  # Remedies. `execute_remedy_plan` is the runtime's own tool (appa-runtime/src/mcp.rs):
  # the hook wire spells it `appa:execute_remedy_plan`, the model sees it as
  # `execute_remedy_plan`, and the policy never names it.
  module AppaIdentity
    extend T::Sig

    ADAPTER = "kagent"
    HOST_NAMESPACE = "host/kagent"
    TOKEN_ENV = "FLEET_APPA_AUTHORITY_TOKEN"
    RELAY_PORT = 18_788
    AUTHORITY_PATH = "/appa/authority"
    RELAY_URL = T.let("http://127.0.0.1:#{RELAY_PORT}#{AUTHORITY_PATH}".freeze, String)
    # The runtime's reserved remedy tool, its hook spelling, and the plan source of the
    # Fleet tool that executes it in the sandbox.
    REMEDY_TOOL = "execute_remedy_plan"
    REMEDY_RAW = "appa:execute_remedy_plan"
    REMEDY_SOURCE = "appa"
    # The human wait of an authority is a durable workflow wait, not part of any request
    # (design §9.6): the gateway answers a consult at once, so the chain is short and only
    # has to widen outwards. The relay gives the gateway RELAY_TIMEOUT_SECONDS; the runtime
    # gives the relay `externals.timeout_ms` (policies/appa/platform.toml, 30_000); and
    # REMEDY_TIMEOUT_SECONDS bounds one remedy end to end (the hook client's /mcp call, the
    # remedy tool's timeout, and the wait for a local host's shared relay port).
    RELAY_TIMEOUT_SECONDS = 20
    REMEDY_TIMEOUT_SECONDS = 60

    # How the gateway tells the relay that a consult opened (or found) an approval nobody
    # has decided yet: this status, which OpenAPPA reads as "no answer" (every non-2xx is,
    # appa-runtime/src/external.rs `post`: the offer stands and may be executed again), with
    # the request id in APPROVAL_HEADER. The sandbox then reports the remedy call as awaiting
    # that approval and the workflow waits for it durably.
    PENDING_STATUS = 409
    APPROVAL_HEADER = "X-Fleet-Approval-Request"
    # Approval request ids the gateway opens for a consult: `<run>:appa:<call digest>`.
    APPROVAL_MARKER = ":appa:"

    # Whether an approval request id is one the gateway's authority endpoint opened.
    sig { params(request_id: String).returns(T::Boolean) }
    def self.authority_request?(request_id)
      request_id.include?(APPROVAL_MARKER)
    end

    # The raw spelling the hook wire carries in `tool`.
    sig { params(tool: Contracts::ToolSchema).returns(String) }
    def self.raw(tool)
      return REMEDY_RAW if tool.source == REMEDY_SOURCE

      server, name = split(tool)
      server.nil? ? "builtin:#{name}" : "mcp:#{server}/#{name}"
    end

    # The canonical id a `[[policy.tool]]` name uses.
    sig { params(tool: Contracts::ToolSchema).returns(String) }
    def self.canonical(tool)
      server, name = split(tool)
      server.nil? ? "#{HOST_NAMESPACE}/#{name}" : "mcp/#{server}/#{name}"
    end

    # The Fleet tool name for a canonical id, or nil for one Fleet never emits.
    sig { params(canonical: String).returns(T.nilable(String)) }
    def self.fleet_name(canonical)
      family, namespace, name = canonical.split("/", 3)
      return nil if name.nil? || name.empty?

      case family
      when "mcp" then "#{namespace}__#{name}"
      when "host" then namespace == "kagent" ? name : nil
      end
    end

    RAW_SPELLING = %r{\bappa:execute_remedy_plan\b|\bmcp:([A-Za-z0-9_-]+)/([A-Za-z0-9_.-]+)|\bbuiltin:([A-Za-z0-9_]+)}

    # Runtime text (feedback, remedy replies) names tools by their raw hook spelling; the
    # model knows them by their Fleet names, so they are spelled back (the kagent plugins'
    # `_for_model` does the same).
    sig { params(text: String).returns(String) }
    def self.for_model(text)
      text.gsub(RAW_SPELLING) do
        match = T.must(Regexp.last_match)
        if match[1] then "#{match[1]}__#{match[2]}"
        elsif match[3] then T.must(match[3])
        else REMEDY_TOOL
        end
      end
    end

    sig { params(tool: Contracts::ToolSchema).returns([T.nilable(String), String]) }
    def self.split(tool)
      server = tool.server
      return [nil, tool.name] if server.nil?

      [server, tool.name.delete_prefix("#{server}__")]
    end

    # ---- run tokens ---------------------------------------------------------------------

    sig { params(secret: String, run_id: String).returns(String) }
    def self.run_token(secret, run_id)
      "#{run_id}.#{OpenSSL::HMAC.hexdigest('SHA256', secret, run_id)}"
    end

    # The run a token names, or nil when it is malformed or not signed with `secret`.
    sig { params(secret: String, token: String).returns(T.nilable(String)) }
    def self.run_from_token(secret, token)
      run_id, _, digest = token.rpartition(".")
      return nil if run_id.empty? || digest.empty?

      expected = OpenSSL::HMAC.hexdigest("SHA256", secret, run_id)
      OpenSSL.fixed_length_secure_compare(expected, digest) ? run_id : nil
    rescue ArgumentError
      nil
    end
  end
end
