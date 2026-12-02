# typed: strict
# frozen_string_literal: true

require "vault"
require "sorbet-runtime"
require "fleet/contracts"
require "fleet/github_app/token_records"
require "fleet/tool_tokens"
require "fleet/vault_policy"

module Fleet
  module Control
    # Per-run Vault tokens (design §10). One run token per run, bound to the run's own
    # generated policy (Fleet::VaultPolicy), TTL bounded by the run's wallclock, revoked by
    # accessor at run end, and under it, when the plan binds a platform tool service a
    # credential, the run's tool token (ADR-0011). The run token's value leaves this class
    # exactly once, to the caller that delivers it into the sandbox environment; the tool
    # token's goes only into its Vault KV record (Fleet::ToolTokens); everything that crosses
    # Temporal carries the run token's accessor only.
    #
    # Control's own Vault token therefore needs: `auth/token/create` with sudo (it names
    # policies it does not hold), `auth/token/revoke-accessor`, create/update/delete on
    # `sys/policies/acl/fleet-run-*`, `fleet-tool-*` and `fleet-mint-*`, create/update/delete on
    # `auth/token/roles/fleet-tool-*`, create/update/delete on the tool token records
    # (`secret/data/fleet/tool-tokens/*`, `secret/metadata/fleet/tool-tokens/*`), and, for
    # GitHub credentials, the broker's paths (Fleet::GithubApp::TokenRecords).
    class Vault
      extend T::Sig

      class RunToken < T::Struct
        const :token, String
        const :accessor, String

        extend T::Sig

        # Keep the secret out of inspect/logs even if a RunToken is printed by mistake.
        sig { returns(String) }
        def inspect
          "#<Fleet::Control::Vault::RunToken accessor=#{accessor} token=[REDACTED]>"
        end
        alias to_s inspect
      end

      # A dynamic database user for one poller tick (design §7.4). Like RunToken, the
      # password never appears in inspect output.
      class DatabaseLease < T::Struct
        const :username, String
        const :password, String
        const :lease_id, T.nilable(String), default: nil

        extend T::Sig

        sig { returns(String) }
        def inspect
          "#<Fleet::Control::Vault::DatabaseLease username=#{username} lease_id=#{lease_id} password=[REDACTED]>"
        end
        alias to_s inspect
      end

      sig do
        params(address: String, token: String, client: T.nilable(::Vault::Client),
               github: T.nilable(GithubApp::TokenRecords), tool_tokens: T.nilable(ToolTokens)).void
      end
      def initialize(address:, token:, client: nil, github: nil, tool_tokens: nil)
        @address = address
        @client = T.let(client || ::Vault::Client.new(address: address, token: token), ::Vault::Client)
        @github = github
        @tool_tokens = T.let(tool_tokens || ToolTokens.new(vault: @client), ToolTokens)
      end

      # Writes the run's generated policies (Fleet::VaultPolicy) and issues the run token with
      # the run policy alone. When a platform tool service of the plan is bound a credential,
      # it also issues the run's tool token (ADR-0011): a child of the run token, created by
      # the run token itself through the run's own token role (`fleet-tool-<run>`, which allows
      # that run's tool policy alone) under the short-lived mint policy. The tool token goes
      # straight into its Vault KV record (Fleet::ToolTokens) and never leaves this method
      # otherwise. The mint policy and the role are deleted before the run token is returned,
      # so the sandbox's token can mint nothing, and at no moment could it mint for another run.
      # Anything that fails leaves no token, record or policy behind.
      sig { params(run_id: String, plan: Contracts::RunPlan, ttl_seconds: Integer).returns(RunToken) }
      def issue_run_token(run_id:, plan:, ttl_seconds:)
        @github&.reopen(run_id) # a retried start: the GitHub broker may mint for the run again
        tool_policy = VaultPolicy.render_tool(plan)
        policies = write_policies(run_id, plan, tool_policy)
        token = T.let(nil, T.nilable(RunToken))
        begin
          token = create_token(run_id, plan.agent, policies, ttl_seconds)
          issue_tool_token(run_id, token, ttl_seconds) unless tool_policy.nil?
          token
        rescue StandardError
          revoke_run(run_id: run_id, accessor: token&.accessor)
          raise
        ensure
          end_minting(run_id) unless tool_policy.nil?
        end
      end

      # Ends the run's credentials: revokes the run token by accessor (and with it the tool
      # token and every lease issued under either), deletes the run's policies and its tool
      # token record, and revokes the GitHub tokens the broker minted for the run. Idempotent:
      # an accessor, policy, record or token that is already gone counts as revoked.
      sig { params(run_id: String, accessor: T.nilable(String)).void }
      def revoke_run(run_id:, accessor:)
        revoke_accessor(accessor) unless accessor.nil?
        [VaultPolicy.name(run_id), VaultPolicy.tool_name(run_id)].each { |policy| delete_policy(policy) }
        end_minting(run_id)
        @tool_tokens.delete(run_id)
        @github&.revoke_run(run_id)
      end

      # Leases a dynamic user from the database secrets engine under the control token.
      # Errors name the role and HTTP status only, never the response body.
      sig { params(role: String).returns(DatabaseLease) }
      def lease_database(role:)
        secret = @client.logical.read("database/creds/#{role}")
        raise Error, "Vault returned no database credentials for role #{role}" if secret.nil?

        username = secret.data[:username].to_s
        password = secret.data[:password].to_s
        raise Error, "Vault database lease for role #{role} has no username" if username.empty?

        DatabaseLease.new(username: username, password: password, lease_id: secret.lease_id)
      rescue ::Vault::HTTPError => e
        raise Error, "Vault database lease for role #{role} failed with HTTP #{e.code}"
      end

      # Revokes a lease early. Idempotent like `revoke_run`.
      sig { params(lease_id: String).returns(T::Boolean) }
      def revoke_lease(lease_id:)
        @client.sys.revoke(lease_id)
        true
      rescue ::Vault::HTTPClientError => e
        raise unless not_found?(e)

        true
      end

      sig { returns(T::Hash[String, T.untyped]) }
      def health
        status = @client.sys.health_status
        { "initialized" => status.initialized?, "sealed" => status.sealed?, "standby" => status.standby?,
          "version" => status.version }
      end

      class Error < StandardError; end

      private

      # Writes the run policy, and with a tool policy also the tool and mint policies and the
      # run's tool role; returns the policies the run token is issued with.
      sig do
        params(run_id: String, plan: Contracts::RunPlan, tool_policy: T.nilable(String)).returns(T::Array[String])
      end
      def write_policies(run_id, plan, tool_policy)
        run_policy = VaultPolicy.name(run_id)
        @client.sys.put_policy(run_policy, VaultPolicy.render(plan))
        return [run_policy] if tool_policy.nil?

        @client.sys.put_policy(VaultPolicy.tool_name(run_id), tool_policy)
        @client.logical.write("auth/token/roles/#{VaultPolicy.tool_role(run_id)}",
                              **VaultPolicy.tool_role_settings(run_id))
        mint = VaultPolicy.mint_name(run_id)
        @client.sys.put_policy(mint, VaultPolicy.render_mint(plan, run_id))
        [run_policy, mint]
      rescue StandardError
        revoke_run(run_id: run_id, accessor: nil)
        raise
      end

      # Takes minting rights away: the mint policy and the run's token role. Tokens the role
      # created live on (they are the run token's children). Already gone counts as done.
      sig { params(run_id: String).void }
      def end_minting(run_id)
        delete_policy(VaultPolicy.mint_name(run_id))
        @client.logical.delete("auth/token/roles/#{VaultPolicy.tool_role(run_id)}")
      end

      # Creates the tool token as the run token (so it is the run token's child) and records it.
      sig { params(run_id: String, run_token: RunToken, ttl_seconds: Integer).void }
      def issue_tool_token(run_id, run_token, ttl_seconds)
        as_run = ::Vault::Client.new(address: @address, token: run_token.token)
        secret = as_run.auth_token.create_with_role(
          VaultPolicy.tool_role(run_id),
          policies: [VaultPolicy.tool_name(run_id)], ttl: "#{ttl_seconds}s", explicit_max_ttl: "#{ttl_seconds}s",
          renewable: false, no_default_policy: true, display_name: "fleet-tool-#{run_id}",
          meta: { "run_id" => run_id }
        )
        auth = secret.auth
        raise Error, "Vault returned no auth block for run #{run_id}'s tool token" if auth.nil?

        @tool_tokens.put(run_id, ToolTokens::Token.new(token: auth.client_token, accessor: auth.accessor))
      end

      sig do
        params(run_id: String, agent: Contracts::AgentRef, policies: T::Array[String], ttl_seconds: Integer)
          .returns(RunToken)
      end
      def create_token(run_id, agent, policies, ttl_seconds)
        secret = @client.auth_token.create(
          policies: policies, ttl: "#{ttl_seconds}s", explicit_max_ttl: "#{ttl_seconds}s", renewable: false,
          no_default_policy: true, display_name: "fleet-run-#{run_id}",
          meta: { "run_id" => run_id, "team" => agent.team, "agent" => agent.name }
        )
        auth = secret.auth
        raise Error, "Vault returned no auth block for run #{run_id}" if auth.nil?

        RunToken.new(token: auth.client_token, accessor: auth.accessor)
      end

      sig { params(accessor: String).void }
      def revoke_accessor(accessor)
        @client.auth_token.revoke_accessor(accessor)
      rescue ::Vault::HTTPClientError => e
        raise unless not_found?(e)
      end

      sig { params(policy: String).void }
      def delete_policy(policy)
        @client.sys.delete_policy(policy)
      rescue ::Vault::HTTPClientError => e
        raise unless e.code == 404
      end

      sig { params(error: ::Vault::HTTPClientError).returns(T::Boolean) }
      def not_found?(error)
        return true if error.code == 404
        return false unless error.code == 400

        Array(error.errors).any? { |m| m.to_s.match?(/invalid accessor|not found/i) }
      end
    end
  end
end
