# typed: strict
# frozen_string_literal: true

require "fileutils"
require "logger"
require "ruby_llm"

module Fleet
  module Brain
    # Refreshes the RubyLLM model registry from the configured providers at worker boot and
    # persists it, so a provider outage at boot falls back to the last good snapshot instead
    # of the bundled (lagging) registry (design §11.2).
    module RegistryRefresh
      extend T::Sig

      # Returns true when the live refresh succeeded, false when the snapshot (or the bundled
      # registry) is in use.
      sig { params(path: String, logger: Logger).returns(T::Boolean) }
      def self.run(path:, logger: Logger.new(IO::NULL))
        RubyLLM.models.refresh!
        FileUtils.mkdir_p(File.dirname(path))
        RubyLLM.models.save_to_json(path)
        logger.info("model registry refreshed: #{RubyLLM.models.all.size} models, snapshot at #{path}")
        true
      rescue StandardError => e
        logger.warn("model registry refresh failed (#{e.class}: #{e.message})")
        if File.exist?(path)
          RubyLLM.models.load_from_json!(path)
          logger.warn("loaded model registry snapshot from #{path} (#{RubyLLM.models.all.size} models)")
        else
          logger.warn("no registry snapshot at #{path}; using the bundled registry")
        end
        false
      end
    end
  end
end
