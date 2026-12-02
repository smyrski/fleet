# typed: strict
# frozen_string_literal: true

require "time"
require "vault"
require "sorbet-runtime"
require "fleet/github_app/api"
require "fleet/vault_kv"

module Fleet
  module GithubApp
    # The installation tokens the broker minted, kept in Vault KV v2 under the control
    # plane's own path (never one a run token can read) until the run ends:
    # `<records>/<run id>/<credential>` holds `token` and `expires_at`. A GitHub token cannot
    # be a Vault lease, so this is how one still ends with its run: control's `revoke_run`
    # revokes every token recorded for the run at GitHub and deletes the records, and the
    # broker hands a run's sandbox the recorded token again rather than minting a second.
    #
    # A mint can still be in flight at GitHub when the run's teardown sweeps, so the two meet
    # through a per-run marker, `<records>/<run id>` (a key of its own beside the run's
    # credential records): `revoke_run` writes the marker first and sweeps after; the broker
    # records a fresh token first and reads the marker after (`revoking?`), revoking the token
    # itself when it is set. Vault orders the four operations, so whichever way they
    # interleave, either the sweep finds the record or the broker finds the marker: a token
    # minted during teardown never outlives it. `reopen` clears the marker when control issues
    # the run new credentials (a sandbox start retried after a failed one).
    #
    # The control token needs create/read on `<mount>/data/<records>/*` and list/delete on
    # `<mount>/metadata/<records>/*`.
    class TokenRecords
      extend T::Sig

      class Record < T::Struct
        const :token, String
        const :expires_at, String
        # The KV v2 version the record was read at, for a check-and-set replacement.
        const :version, Integer, default: 0

        extend T::Sig

        sig { returns(String) }
        def inspect
          "#<Fleet::GithubApp::TokenRecords::Record expires_at=#{expires_at} token=[REDACTED]>"
        end
        alias to_s inspect
      end

      SEGMENT = /\A[A-Za-z0-9_.-]+\z/

      sig { params(vault: ::Vault::Client, api: Api, path: String).void }
      def initialize(vault:, api:, path:)
        problem = VaultKv.error(path)
        raise ArgumentError, "GitHub token records #{problem}" unless problem.nil?

        @vault = vault
        @api = api
        mount, rest = path.split("/", 2)
        @mount = T.let(mount.to_s, String)
        @rest = T.let(rest.to_s, String)
      end

      # Records `token` only if the record is still at `version` (KV v2 check-and-set; 0 for
      # none), so two mints racing for one credential cannot overwrite each other and leave a
      # token unrecorded. False when another write got there first.
      sig { params(run_id: String, credential: String, token: Api::Token, version: Integer).returns(T::Boolean) }
      def put(run_id, credential, token, version: 0)
        @vault.logical.write(data_path(run_id, credential),
                             data: { "token" => token.token, "expires_at" => token.expires_at },
                             options: { "cas" => version })
        true
      rescue ::Vault::HTTPClientError => e
        raise unless e.code == 400 && e.message.include?("check-and-set")

        false
      end

      sig { params(run_id: String, credential: String).returns(T.nilable(Record)) }
      def get(run_id, credential)
        secret = @vault.logical.read(data_path(run_id, credential))&.data
        data = secret&.dig(:data)
        return nil if data.nil?

        Record.new(token: data[:token].to_s, expires_at: data[:expires_at].to_s,
                   version: secret.dig(:metadata, :version).to_i)
      end

      # Deletes one record (the broker's own, after it revoked a token minted during teardown).
      sig { params(run_id: String, credential: String).void }
      def delete(run_id, credential)
        @vault.logical.delete("#{@mount}/metadata/#{@rest}/#{segment(run_id)}/#{segment(credential)}")
      end

      # Marks the run's GitHub tokens as ending, then revokes every token recorded for the run
      # and deletes its records; returns how many. The marker stays until `reopen`, so a token
      # the broker records after the sweep is revoked by the broker itself.
      sig { params(run_id: String).returns(Integer) }
      def revoke_run(run_id)
        @vault.logical.write(marker_path(run_id), data: { "revoking" => "true" })
        keys = @vault.logical.list("#{@mount}/metadata/#{@rest}/#{segment(run_id)}")
        keys.each do |credential|
          record = get(run_id, credential)
          @api.revoke(record.token) unless record.nil? || record.token.empty?
          delete(run_id, credential)
        end
        keys.size
      end

      # Whether the run's teardown has begun revoking its GitHub tokens.
      sig { params(run_id: String).returns(T::Boolean) }
      def revoking?(run_id)
        !@vault.logical.read(marker_path(run_id)).nil?
      end

      # Clears the marker: control issued the run new credentials.
      sig { params(run_id: String).void }
      def reopen(run_id)
        @vault.logical.delete("#{@mount}/metadata/#{@rest}/#{segment(run_id)}")
      end

      private

      sig { params(run_id: String).returns(String) }
      def marker_path(run_id)
        "#{@mount}/data/#{@rest}/#{segment(run_id)}"
      end

      sig { params(run_id: String, credential: String).returns(String) }
      def data_path(run_id, credential)
        "#{@mount}/data/#{@rest}/#{segment(run_id)}/#{segment(credential)}"
      end

      sig { params(value: String).returns(String) }
      def segment(value)
        raise ArgumentError, "#{value.inspect} cannot be a Vault path segment" unless SEGMENT.match?(value)

        value
      end
    end
  end
end
