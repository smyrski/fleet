# typed: strict
# frozen_string_literal: true

require "optparse"
require "sorbet-runtime"
require "fleet/controller"

module Fleet
  module CLI
    # `fleet bundle <agent-dir> --out <dir> [--catalog <agents-repo-root>]`
    # Validates the agent, then writes `<out>/<hex>.tar.gz` with manifest.json and
    # appa.toml inside (and alongside). Exit 0 on success, 1 on validation or build errors.
    class Bundle
      extend T::Sig

      sig { void }
      def initialize
        @catalog_root = T.let(nil, T.nilable(String))
        @out = T.let(nil, T.nilable(String))
      end

      sig { params(argv: T::Array[String]).returns(Integer) }
      def run(argv)
        dir = parse(argv)
        out = @out
        if dir.nil? || out.nil?
          warn "usage: fleet bundle <agent-dir> --out DIR [--catalog ROOT]"
          return 2
        end
        root = @catalog_root || Controller::Catalog.detect_root(dir)
        catalog = Controller::Catalog.load(root)
        result = Controller::Validator.validate(dir, catalog, repo_root: root)
        unless result.ok?
          result.errors.each { |i| warn "error #{i.path}: #{i.message}" }
          return 1
        end
        built = Controller::Bundle.build(dir, catalog, out_dir: out, repo_root: root)
        puts "#{built.bundle_hash} #{built.bundle_path}"
        0
      rescue Controller::Catalog::Error, Controller::ScriptIntrospector::Error => e
        warn "bundle error: #{e.message}"
        1
      end

      private

      sig { params(argv: T::Array[String]).returns(T.nilable(String)) }
      def parse(argv)
        OptionParser.new do |o|
          o.banner = "usage: fleet bundle <agent-dir> --out DIR [--catalog ROOT]"
          o.on("--out DIR", "Directory to write the bundle into") { |v| @out = v }
          o.on("--catalog ROOT", "Agents repository root holding tools/ and skills/") { |v| @catalog_root = v }
        end.parse!(argv)
        argv.first
      end
    end
  end
end
