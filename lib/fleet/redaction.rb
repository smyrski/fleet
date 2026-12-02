# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"

module Fleet
  # Shared secret detection for what leaves the platform as telemetry: span attributes
  # (Fleet::Telemetry) and SIEM records (Fleet::Siem). Keys that name a secret and values
  # that look like one (provider keys, cloud and Vault tokens, bearer headers, private key
  # blocks, JWTs) are replaced by REDACTED. It is a backstop: neither exporter is ever
  # handed a credential value on purpose.
  module Redaction
    extend T::Sig

    REDACTED = "[redacted]"

    # A key whose last segment names a secret (`token`, `api_key`, `password`, ...). Counts
    # such as `input_tokens` and names such as `credential` (a credential's name) are not.
    SECRET_KEY = /(?:\A|[._-])(?:pass(?:word|wd)?|secret|token|api[_-]?key|authorization|private[_-]?key|
                    session[_-]?token|client[_-]?secret|cookie)\z/ix

    SECRET_VALUE = T.let(Regexp.union(
                           /\bsk-[A-Za-z0-9_-]{16,}/,                 # OpenAI / Anthropic style API keys
                           /\b(?:AKIA|ASIA)[0-9A-Z]{16}\b/,           # AWS access key ids
                           /\bgh[pousr]_[A-Za-z0-9]{20,}/,            # GitHub tokens
                           /\bxox[abeprs]-[A-Za-z0-9-]{10,}/,         # Slack tokens
                           /\bhv[sbr]\.[A-Za-z0-9_-]{20,}/,           # Vault service / batch / recovery tokens
                           /-----BEGIN [A-Z ]*PRIVATE KEY-----/,
                           %r{\bBearer\s+[A-Za-z0-9._~+/=-]{8,}}i,
                           /\beyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\./ # JWTs
                         ), Regexp)

    sig { params(key: String).returns(T::Boolean) }
    def self.secret_key?(key)
      key.match?(SECRET_KEY)
    end

    sig { params(value: String).returns(T::Boolean) }
    def self.secret_value?(value)
      value.match?(SECRET_VALUE)
    end

    # The value with every secret-named entry and every secret-looking string replaced.
    sig { params(value: T.untyped).returns(T.untyped) }
    def self.scrub(value)
      case value
      when Hash then value.to_h { |k, v| [k, secret_key?(k.to_s) ? REDACTED : scrub(v)] }
      when Array then value.map { |v| scrub(v) }
      when String then secret_value?(value) ? REDACTED : value
      else value
      end
    end
  end
end
