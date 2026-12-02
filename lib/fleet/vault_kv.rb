# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"

module Fleet
  # The one convention for a `kv` credential's `path` (design §10, KV v2): the mount
  # followed by the secret's path in it, exactly what `vault kv get <path>` takes.
  # `secret/fleet/notion/payments` is the secret `fleet/notion/payments` on the `secret`
  # mount. Vault's KV v2 API puts `data/` after the mount, so the sandbox reads
  # `secret/data/fleet/notion/payments`; the author never writes `data/` and the reader
  # never prefixes a mount of its own. The validator and the sandbox both go through here.
  module VaultKv
    extend T::Sig

    SEGMENT = /\A[A-Za-z0-9_.-]+\z/
    API_SEGMENTS = %w[data metadata].freeze

    # Why `path` is not a valid kv credential path, or nil when it is.
    sig { params(path: String).returns(T.nilable(String)) }
    def self.error(path)
      segments = path.split("/", -1)
      return "kv path #{path.inspect} must be <mount>/<path>, e.g. secret/fleet/team/name" if segments.size < 2
      unless segments.all? { |s| SEGMENT.match?(s) }
        return "kv path #{path.inspect} has an empty or invalid segment (letters, digits, _ . - only)"
      end
      return nil unless API_SEGMENTS.include?(segments[1])

      "kv path #{path.inspect} names the KV v2 API path; write it as `vault kv get` takes it " \
        "(#{([segments[0]] + segments.drop(2)).join('/')})"
    end

    # The KV v2 logical read path for `path`: `<mount>/data/<rest>`.
    sig { params(path: String).returns(String) }
    def self.data_path(path)
      problem = error(path)
      raise ArgumentError, problem unless problem.nil?

      mount, rest = path.split("/", 2)
      "#{mount}/data/#{rest}"
    end
  end
end
