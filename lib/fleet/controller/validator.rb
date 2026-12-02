# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/contracts"
require "fleet/schema/agent_manifest"
require "fleet/controller/catalog"
require "fleet/controller/resolver"
require "fleet/controller/script_introspector"
require "fleet/controller/summary"
require "fleet/controller/validator/report"
require "fleet/controller/validator/reference_checks"
require "fleet/controller/validator/policy_checks"
require "fleet/controller/validator/prompt_checks"
require "fleet/controller/validator/flow_checks"

module Fleet
  module Controller
    # `fleet validate` (design §5.4): schema validation, reference checks, policy checks,
    # prompt lint and the information-flow policy (`appa describe --check`, `appa replay`)
    # over one agent directory, plus the reviewer summary. Schema failures stop
    # the run early because nothing typed can be built from an invalid document.
    class Validator
      extend T::Sig

      class Result < T::Struct
        extend T::Sig

        const :dir, String
        const :agent, T.nilable(String)
        const :errors, T::Array[Issue]
        const :warnings, T::Array[Issue]
        const :summary, T.nilable(Summary)
        const :plan, T.nilable(Contracts::RunPlan)

        sig { returns(T::Boolean) }
        def ok?
          errors.empty?
        end

        sig { returns(T::Hash[String, T.untyped]) }
        def to_h
          { "ok" => ok?, "dir" => dir, "agent" => agent,
            "errors" => errors.map(&:serialize), "warnings" => warnings.map(&:serialize),
            "summary" => summary&.to_h }
        end
      end

      sig do
        params(dir: String, catalog: Catalog, introspector: ScriptIntrospector, repo_root: T.nilable(String),
               appa: AppaCli).returns(Result)
      end
      def self.validate(dir, catalog, introspector: ScriptIntrospector.new, repo_root: nil, appa: AppaCli.from_env)
        dir = File.expand_path(dir)
        report = Report.new
        manifest = load_manifest(dir, repo_root, report)
        return result(dir, nil, report) if manifest.nil?

        ReferenceChecks.run(manifest, catalog, report)
        PromptChecks.run(manifest, report)
        plan = resolve(manifest, catalog, introspector, report)
        return result(dir, manifest, report) if plan.nil?

        PolicyChecks.run(manifest, plan, report)
        check_names(plan, report)
        FlowChecks.run(manifest, plan, catalog, dir: dir, appa: appa, report: report)
        result(dir, manifest, report, plan)
      end

      sig { params(dir: String, repo_root: T.nilable(String), report: Report).returns(T.nilable(Schema::AgentManifest)) }
      def self.load_manifest(dir, repo_root, report)
        Schema::AgentManifest.load(dir, repo_root: repo_root)
      rescue Schema::LoadError => e
        e.errors.each { |err| report.error(err.path, err.message) }
        report.error("agent.yaml", e.message) if e.errors.empty?
        nil
      end

      sig do
        params(manifest: Schema::AgentManifest, catalog: Catalog, introspector: ScriptIntrospector, report: Report)
          .returns(T.nilable(Contracts::RunPlan))
      end
      def self.resolve(manifest, catalog, introspector, report)
        Resolver.resolve(manifest, catalog, introspector: introspector)
      rescue ScriptIntrospector::Error => e
        report.error("#/spec/tools/scripts", e.message)
        nil
      rescue Resolver::Error => e
        report.error("#/spec/tools", e.message)
        nil
      end

      sig { params(plan: Contracts::RunPlan, report: Report).void }
      def self.check_names(plan, report)
        plan.tools.map(&:name).tally.each do |name, count|
          report.error("#/spec/tools", "tool name #{name} is exposed #{count} times") if count > 1
        end
        plan.tools.each do |tool|
          next if tool.name.match?(/\A[a-z][a-z0-9_]*\z/)

          report.error("#/spec/tools", "tool name #{tool.name} is not a valid identifier")
        end
      end

      sig do
        params(dir: String, manifest: T.nilable(Schema::AgentManifest), report: Report,
               plan: T.nilable(Contracts::RunPlan)).returns(Result)
      end
      def self.result(dir, manifest, report, plan = nil)
        summary = plan.nil? ? nil : Summary.from_plan(T.must(manifest), plan)
        Result.new(dir: dir, agent: manifest&.agent&.to_s, errors: report.errors, warnings: report.warnings,
                   summary: summary, plan: plan)
      end
    end
  end
end
