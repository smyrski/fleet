# typed: strict
# frozen_string_literal: true

require "vault"
require "sorbet-runtime"
require "fleet/vault_kv"

module Fleet
  # Where a run's tool token waits for the platform tool services (ADR-0011, design §10
  # "Tool token"): Vault KV v2 under the control plane's own path (FLEET_TOOL_TOKEN_RECORDS,
  # default `secret/fleet/tool-tokens/<run>`), which no run or tool policy grants. Control
  # writes the record when it issues the run's tokens and deletes it when it revokes them;
  # the Rails mounts read it when a run's tool service first leases a credential. The token
  # never reaches Postgres, a log, an activity payload or Temporal history, and the record
  # outlives nothing: revoking the run token revokes the tool token whatever happens to the
  # record.
  class ToolTokens
    extend T::Sig

    DEFAULT_PATH = "secret/fleet/tool-tokens"
    PATH_ENV = "FLEET_TOOL_TOKEN_RECORDS"
    SEGMENT = /\A[A-Za-z0-9_.-]+\z/

    class Token < T::Struct
      const :token, String
      const :accessor, String

      extend T::Sig

      sig { returns(String) }
      def inspect
        "#<Fleet::ToolTokens::Token accessor=#{accessor} token=[REDACTED]>"
      end
      alias to_s inspect
    end

    # The records on the process's own Vault token (VAULT_ADDR, VAULT_TOKEN), or nil
    # without Vault.
    sig { params(env: T::Hash[String, T.nilable(String)]).returns(T.nilable(ToolTokens)) }
    def self.from_env(env)
      address = env["VAULT_ADDR"]
      token = env["VAULT_TOKEN"]
      return nil if address.nil? || token.nil?

      new(vault: ::Vault::Client.new(address: address, token: token), path: env[PATH_ENV] || DEFAULT_PATH)
    end

    sig { params(vault: ::Vault::Client, path: String).void }
    def initialize(vault:, path: DEFAULT_PATH)
      problem = VaultKv.error(path)
      raise ArgumentError, "tool token records #{problem}" unless problem.nil?

      @vault = vault
      mount, rest = path.split("/", 2)
      @mount = T.let(mount.to_s, String)
      @rest = T.let(rest.to_s, String)
    end

    sig { params(run_id: String, token: Token).void }
    def put(run_id, token)
      @vault.logical.write("#{@mount}/data/#{@rest}/#{segment(run_id)}",
                           data: { "token" => token.token, "accessor" => token.accessor })
    end

    sig { params(run_id: String).returns(T.nilable(Token)) }
    def get(run_id)
      data = @vault.logical.read("#{@mount}/data/#{@rest}/#{segment(run_id)}")&.data&.dig(:data)
      return nil if data.nil? || data[:token].to_s.empty?

      Token.new(token: data[:token].to_s, accessor: data[:accessor].to_s)
    end

    # Deletes every version of the run's record; a record that is already gone counts.
    sig { params(run_id: String).void }
    def delete(run_id)
      @vault.logical.delete("#{@mount}/metadata/#{@rest}/#{segment(run_id)}")
    end

    private

    sig { params(value: String).returns(String) }
    def segment(value)
      raise ArgumentError, "#{value.inspect} cannot be a Vault path segment" unless SEGMENT.match?(value)

      value
    end
  end
end
