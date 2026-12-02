# typed: strict
# frozen_string_literal: true

require "fileutils"
require "json"
require "securerandom"
require "sorbet-runtime"

module Fleet
  module Dev
    # The local fleet's own secrets: Rails' secret key base, the web UI password, and one
    # gateway bearer secret per trigger source. Generated on the first `bin/dev up` into
    # tmp/dev/<project>/secrets.json (git-ignored, mode 0600) and kept across `down` and
    # `reset`, so a saved browser password keeps working. Nothing here guards anything but a
    # developer's own loopback ports; provider keys are never stored here.
    class Secrets < T::Struct
      extend T::Sig

      SOURCES = %w[alertmanager grafana generic api database queue appa].freeze

      const :secret_key_base, String
      const :ui_password, String
      const :webhooks, T::Hash[String, String]

      # Reads the file, filling in (and saving) anything missing, or creates it.
      sig { params(path: String).returns(Secrets) }
      def self.load_or_create(path)
        stored = File.file?(path) ? JSON.parse(File.read(path)) : {}
        raise Error, "#{path} is not a JSON object; delete it to start over" unless stored.is_a?(Hash)

        secrets = from_hash(stored)
        save(path, secrets) unless secrets.serialize == stored
        secrets
      rescue JSON::ParserError => e
        raise Error, "#{path} is not valid JSON (#{e.message}); delete it to start over"
      end

      sig { params(stored: T::Hash[String, T.untyped]).returns(Secrets) }
      def self.from_hash(stored)
        hooks = stored["webhooks"].is_a?(Hash) ? stored["webhooks"] : {}
        new(secret_key_base: text(stored["secret_key_base"]) || SecureRandom.hex(64),
            ui_password: text(stored["ui_password"]) || SecureRandom.alphanumeric(20),
            webhooks: SOURCES.to_h { |s| [s, text(hooks[s]) || "dev-#{s}-#{SecureRandom.hex(16)}"] })
      end

      sig { params(value: T.untyped).returns(T.nilable(String)) }
      def self.text(value)
        value.is_a?(String) && !value.empty? ? value : nil
      end

      sig { params(path: String, secrets: Secrets).void }
      def self.save(path, secrets)
        FileUtils.mkdir_p(File.dirname(path))
        File.open(path, File::WRONLY | File::CREAT | File::TRUNC, 0o600) do |file|
          file.write("#{JSON.pretty_generate(secrets.serialize)}\n")
        end
        File.chmod(0o600, path)
      end

      sig { params(source: String).returns(String) }
      def webhook(source) = webhooks.fetch(source)
    end
  end
end
