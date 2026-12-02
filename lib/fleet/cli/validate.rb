# typed: strict
# frozen_string_literal: true

require "json"
require "optparse"
require "sorbet-runtime"
require "fleet/controller"

module Fleet
  module CLI
    # `fleet validate <agent-dir> [--catalog <agents-repo-root>] [--base <agent-dir>] [--json]`
    # Runs the controller validator over one agent directory and prints the findings and
    # the reviewer summary. Exit 0 when there are no errors, 1 otherwise.
    class Validate
      extend T::Sig

      sig { void }
      def initialize
        @catalog_root = T.let(nil, T.nilable(String))
        @base = T.let(nil, T.nilable(String))
        @json = T.let(false, T::Boolean)
      end

      sig { params(argv: T::Array[String]).returns(Integer) }
      def run(argv)
        dir = parse(argv)
        if dir.nil?
          warn "usage: fleet validate <agent-dir> [--catalog ROOT] [--base DIR] [--json]"
          return 2
        end
        root = @catalog_root || Controller::Catalog.detect_root(dir)
        catalog = Controller::Catalog.load(root)
        result = Controller::Validator.validate(dir, catalog, repo_root: root)
        diff = diff_against_base(result, catalog, root)
        @json ? print_json(result, diff) : print_text(result, diff)
        result.ok? ? 0 : 1
      rescue Controller::Catalog::Error => e
        warn "catalog error: #{e.message}"
        1
      end

      sig do
        params(result: Controller::Validator::Result, catalog: Controller::Catalog, root: T.nilable(String))
          .returns(T.nilable(Controller::Summary::Diff))
      end
      def diff_against_base(result, catalog, root)
        head = result.summary
        return nil if head.nil?

        base_dir = @base
        base = base_dir.nil? ? nil : Controller::Validator.validate(base_dir, catalog, repo_root: root).summary
        Controller::Summary.diff(base, head)
      end

      sig { params(result: Controller::Validator::Result, diff: T.nilable(Controller::Summary::Diff)).void }
      def print_json(result, diff)
        puts JSON.pretty_generate(result.to_h.merge("diff" => diff&.to_h))
      end

      sig { params(result: Controller::Validator::Result, diff: T.nilable(Controller::Summary::Diff)).void }
      def print_text(result, diff)
        puts "#{result.ok? ? 'OK  ' : 'FAIL'} #{result.agent || result.dir}"
        result.errors.each { |i| puts "  error    #{i.path}: #{i.message}" }
        result.warnings.each { |i| puts "  warning  #{i.path}: #{i.message}" }
        summary = result.summary
        return if summary.nil?

        print_summary(summary)
        print_diff(T.must(diff)) # always computed when a summary exists
      end

      sig { params(summary: Controller::Summary).void }
      def print_summary(summary)
        puts "  tools:        #{summary.tools.join(', ')}"
        unless summary.tools_requiring_approval.empty?
          puts "  approval:     #{summary.tools_requiring_approval.join(', ')}"
        end
        puts "  credentials:  #{summary.credentials.map { |c| "#{c.name} (#{c.engine})" }.join(', ')}"
        puts "  budget:       #{summary.budget.map { |k, v| "#{k}=#{v}" }.join(' ')}"
        puts "  triggers:     #{summary.triggers.join(', ')}"
      end

      sig { params(diff: Controller::Summary::Diff).void }
      def print_diff(diff)
        puts "  added tools:  #{diff.added_tools.join(', ')}" unless diff.added_tools.empty?
        puts "  added creds:  #{diff.added_credentials.join(', ')}" unless diff.added_credentials.empty?
        puts "  PRIVILEGE INCREASED" if diff.privilege_increased
      end

      private

      sig { params(argv: T::Array[String]).returns(T.nilable(String)) }
      def parse(argv)
        OptionParser.new do |o|
          o.banner = "usage: fleet validate <agent-dir> [--catalog ROOT] [--base DIR] [--json]"
          o.on("--catalog ROOT", "Agents repository root holding tools/ and skills/") { |v| @catalog_root = v }
          o.on("--base DIR", "Previously merged agent directory to diff against") { |v| @base = v }
          o.on("--json", "Print the result as JSON") { @json = true }
        end.parse!(argv)
        argv.first
      end
    end
  end
end
