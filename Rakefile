# typed: false
# frozen_string_literal: true

require_relative "config/application"

Rails.application.load_tasks

# The test and lint tasks need the development and test gems. The platform image bundles
# without them (deploy/images/platform/Containerfile), and `bin/rails db:migrate` there
# loads this file too, so they are defined only when those gems are installed.
begin
  require "rspec/core/rake_task"
  require "rubocop/rake_task"
rescue LoadError
  nil
else
  # Unit and request specs (the 100% coverage gate). spec/e2e is excluded by .rspec.
  RSpec::Core::RakeTask.new(:spec)

  # End-to-end suite against podman compose, real processes, and a fake LLM (docs/e2e.md).
  # Not part of the default task. SPEC=spec/e2e/foo_spec.rb runs one file.
  desc "Run the end-to-end suite (podman compose, Postgres, Temporal, real workers, fake LLM)"
  RSpec::Core::RakeTask.new(:e2e) do |t|
    t.rspec_opts = "--options .rspec-e2e"
    t.pattern = "spec/e2e/**/*_spec.rb"
  end
  RuboCop::RakeTask.new(:lint)

  desc "Run Sorbet type checker"
  task typecheck: :environment do
    sh "bundle exec srb tc"
  end

  task default: %i[lint typecheck spec]
end
