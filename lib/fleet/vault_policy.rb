# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/contracts"
require "fleet/credential_rules"
require "fleet/vault_kv"

module Fleet
  # The Vault policies of one run (design §10, "Generated policies"), rendered from the run
  # plan. Control writes them when it issues the run token and deletes them when it revokes
  # it. A run's credentials split by who leases them (ADR-0011):
  #
  #   fleet-run-<run>   the run token, which the sandbox holds: the lease paths of the
  #                     credentials of servers the sandbox opens itself (a team catalog
  #                     server, ADR-0010, or the agent's scripts server), plus
  #                     `auth/token/lookup-self`, which is how the GitHub broker
  #                     authenticates the run.
  #   fleet-tool-<run>  the tool token, a child of the run token that never leaves the
  #                     control plane: the lease paths of the credentials bound to platform
  #                     tool services (`McpServerSpec#service`), which lease them themselves.
  #   fleet-mint-<run>  lets the run token create the tool token through the run's own token
  #                     role, `fleet-tool-<run>`, so the tool token is the run token's child.
  #                     That role allows exactly one policy, `fleet-tool-<run>`, so even while
  #                     the mint policy exists the run token can create no token carrying
  #                     another run's tool policy. Control deletes the mint policy and the role
  #                     as soon as the tool token exists, before the run token leaves the
  #                     control plane.
  #
  # A credential bound to both kinds of server is in both policies. A credential that only
  # feeds a database trigger, which control leases itself, is in neither. Lease paths:
  #
  #   kubernetes  <mount>/creds/<role>      update, kubernetes_namespace pinned to the
  #                                         credential's namespace (the engine issues on write);
  #                                         the mount is `kubernetes`, or `kubernetes-<cluster>`
  #                                         for a credential's non-default cluster
  #   aws         aws/creds/<role>          update (written with the STS ttl)
  #   database    database/creds/<role>     read
  #   kv          <mount>/data/<path>       read
  #   github      none: the control plane's broker mints the token (Fleet::GithubApp)
  #
  # Approval-gated credentials are in the policies too: Vault cannot tell one invocation from
  # another, so a tool service leases a gated credential only for a call whose approval it
  # finds in the registry (Fleet::MCP::RunContext), and Vault bounds the run to the
  # credentials its reviewed YAML names.
  module VaultPolicy
    extend T::Sig

    PREFIX = "fleet-run-"
    TOOL_PREFIX = "fleet-tool-"
    MINT_PREFIX = "fleet-mint-"
    LOOKUP_SELF = "auth/token/lookup-self"

    # One `path` block: the path, its capability, and the parameters a request may carry
    # (name => allowed values, [] for any value); none means no restriction.
    class Rule < T::Struct
      const :path, String
      const :capability, String
      const :allowed_parameters, T.nilable(T::Hash[String, T::Array[String]]), default: nil
    end

    sig { params(run_id: String).returns(String) }
    def self.name(run_id)
      "#{PREFIX}#{segment!(run_id)}"
    end

    sig { params(run_id: String).returns(String) }
    def self.tool_name(run_id)
      "#{TOOL_PREFIX}#{segment!(run_id)}"
    end

    sig { params(run_id: String).returns(String) }
    def self.mint_name(run_id)
      "#{MINT_PREFIX}#{segment!(run_id)}"
    end

    # The run token's HCL for `plan`'s run. Raises ArgumentError for a credential whose role
    # or path cannot be written into a policy (the validator rejects those first).
    sig { params(plan: Contracts::RunPlan).returns(String) }
    def self.render(plan)
      hcl(plan, [Rule.new(path: LOOKUP_SELF, capability: "read")] + rules(plan, sandbox_credentials(plan)))
    end

    # The tool token's HCL, or nil when no platform tool service of the plan is bound a
    # credential (the run then gets no tool token).
    sig { params(plan: Contracts::RunPlan).returns(T.nilable(String)) }
    def self.render_tool(plan)
      found = rules(plan, service_credentials(plan))
      found.empty? ? nil : hcl(plan, found)
    end

    # The mint policy: create a child token through the run's own tool role, nothing else.
    sig { params(plan: Contracts::RunPlan, run_id: String).returns(String) }
    def self.render_mint(plan, run_id)
      hcl(plan, [Rule.new(path: "auth/token/create/#{tool_role(run_id)}", capability: "update")])
    end

    # The run's token role (`fleet-tool-<run>`, a token role, not a policy), which allows the
    # run's tool policy alone.
    sig { params(run_id: String).returns(String) }
    def self.tool_role(run_id)
      tool_name(run_id)
    end

    # The role's settings: tokens it creates hold exactly the run's tool policy, stay children
    # of the caller, cannot be renewed and get no default policy.
    sig { params(run_id: String).returns(T::Hash[Symbol, T.untyped]) }
    def self.tool_role_settings(run_id)
      { allowed_policies: [tool_name(run_id)], orphan: false, renewable: false, token_no_default_policy: true,
        token_type: "service" }
    end

    # The names of the credentials the sandbox leases: those of servers it opens itself.
    sig { params(plan: Contracts::RunPlan).returns(T::Array[String]) }
    def self.sandbox_credentials(plan)
      plan.mcp_servers.reject(&:service).flat_map(&:all_credentials).uniq
    end

    # The names of the credentials platform tool services lease with the tool token.
    sig { params(plan: Contracts::RunPlan).returns(T::Array[String]) }
    def self.service_credentials(plan)
      plan.mcp_servers.select(&:service).flat_map(&:all_credentials).uniq
    end

    # The rule one credential's lease needs, or nil when it has none.
    sig { params(spec: Contracts::CredentialSpec).returns(T.nilable(Rule)) }
    def self.rule(spec)
      case spec.engine
      when "kubernetes"
        namespace = spec.namespace
        raise ArgumentError, "kubernetes credential #{spec.name} needs a namespace" if namespace.nil?

        Rule.new(path: "#{CredentialRules.kubernetes_mount(spec)}/creds/#{CredentialRules.role!(spec)}",
                 capability: "update",
                 allowed_parameters: { "kubernetes_namespace" => [namespace], "ttl" => [] })
      when "aws" then Rule.new(path: "aws/creds/#{CredentialRules.role!(spec)}", capability: "update")
      when "database" then Rule.new(path: "database/creds/#{CredentialRules.role!(spec)}", capability: "read")
      when "kv"
        path = spec.path
        raise ArgumentError, "kv credential #{spec.name} needs a path" if path.nil?

        Rule.new(path: VaultKv.data_path(path), capability: "read")
      end
    end

    sig { params(plan: Contracts::RunPlan, names: T::Array[String]).returns(T::Array[Rule]) }
    def self.rules(plan, names)
      plan.credentials.select { |c| names.include?(c.name) }.filter_map { |c| rule(c) }
          .uniq { |r| [r.path, r.capability, r.allowed_parameters] }
    end

    sig { params(plan: Contracts::RunPlan, rules: T::Array[Rule]).returns(String) }
    def self.hcl(plan, rules)
      body = rules.map do |rule|
        params = rule.allowed_parameters
        allowed = if params.nil?
                    ""
                  else
                    entries = params.map { |key, values| "    \"#{key}\" = #{values.inspect}\n" }.join
                    "  allowed_parameters = {\n#{entries}  }\n"
                  end
        %(path "#{rule.path}" {\n  capabilities = ["#{rule.capability}"]\n#{allowed}}\n)
      end
      "# Generated by Fleet for one run of #{plan.agent}; do not edit.\n#{body.join}"
    end

    sig { params(run_id: String).returns(String) }
    def self.segment!(run_id)
      raise ArgumentError, "run id #{run_id.inspect} cannot name a Vault policy" unless
        CredentialRules::SEGMENT.match?(run_id)

      run_id
    end

    private_class_method :rules, :hcl, :segment!
  end
end
