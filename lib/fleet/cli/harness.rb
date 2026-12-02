# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/controller"
require "fleet/money"
require "fleet/registry"
require "fleet/agent_test/runner"

module Fleet
  module CLI
    # Plumbing shared by `fleet test`, `fleet eval` and `fleet record`: the registry store
    # (in memory, or Postgres through the boot file, loaded only when asked for so the CLI
    # stays Rails-free otherwise), agent validation, and money formatting.
    module Harness
      extend T::Sig

      DEFAULT_BOOT_FILE = T.let(File.expand_path("../../../config/environment.rb", __dir__), String)

      Env = T.type_alias { T::Hash[String, T.nilable(String)] }

      # The Postgres registry at `url`: the boot file (Rails' config/environment.rb unless
      # FLEET_BOOT_FILE names another, as for the workers) is required first.
      sig { params(url: String, env: Env).returns(Registry::Store) }
      def self.database_store(url, env)
        require env.fetch("FLEET_BOOT_FILE", nil) || DEFAULT_BOOT_FILE
        T.let(T.unsafe(Registry.const_get(:ActiveRecordStore)).connect(url), Registry::Store) # rubocop:disable Sorbet/ConstantsFromStrings
      end

      # An in-memory store per case, or one Postgres store for all of them.
      sig { params(url: T.nilable(String), env: Env).returns(AgentTest::Runner::StoreFactory) }
      def self.store_factory(url, env)
        return -> { Registry::MemoryStore.new } if url.nil?

        store = database_store(url, env)
        -> { store }
      end

      # Validates the agent as `fleet validate` does, printing each error to stderr.
      # Returns the catalog root and catalog when it is valid, nil otherwise.
      sig do
        params(dir: String, catalog_root: T.nilable(String))
          .returns(T.nilable([T.nilable(String), Controller::Catalog]))
      end
      def self.validate(dir, catalog_root)
        root = catalog_root || Controller::Catalog.detect_root(dir)
        catalog = Controller::Catalog.load(root)
        result = Controller::Validator.validate(dir, catalog, repo_root: root)
        return [root, catalog] if result.ok?

        result.errors.each { |i| warn "error #{i.path}: #{i.message}" }
        nil
      end

      sig { params(micros: Integer).returns(String) }
      def self.dollars(micros)
        Money.format_usd(micros, places: Money::MAX_DECIMALS)
      end
    end
  end
end
