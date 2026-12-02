# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/schema/agent_manifest"
require "fleet/credential_rules"
require "fleet/controller/catalog"
require "fleet/controller/credential_binding"
require "fleet/controller/validator/report"

module Fleet
  module Controller
    class Validator
      # Design §5.4 step 2: every reference in agent.yaml points at something real.
      module ReferenceChecks
        extend T::Sig

        sig { params(manifest: Schema::AgentManifest, catalog: Catalog, report: Report).void }
        def self.run(manifest, catalog, report)
          check_mcp(manifest, catalog, report)
          check_scripts(manifest, report)
          check_skills(manifest, report)
          check_credentials(manifest, report)
          check_builtins(manifest, report)
        end

        sig { params(manifest: Schema::AgentManifest, catalog: Catalog, report: Report).void }
        def self.check_mcp(manifest, catalog, report)
          manifest.tools.mcp.each_with_index do |config, i|
            path = "#/spec/tools/mcp/#{i}"
            entry = catalog.find(config.ref)
            if entry.nil?
              report.error("#{path}/ref", "unknown catalog tool #{config.ref} (known: #{catalog.names.join(', ')})")
              next
            end
            check_mcp_entry(entry, config, path, report)
            CredentialBinding.bind(entry, config, manifest.credentials).errors.each do |message|
              report.error("#{path}/credentials", message)
            end
          end
        end

        sig { params(entry: CatalogEntry, config: Schema::McpToolConfig, path: String, report: Report).void }
        def self.check_mcp_entry(entry, config, path, report)
          allowed = config.allow || entry.tools.keys
          (config.allow || []).each do |name|
            report.error("#{path}/allow", "#{entry.name} has no tool #{name}") unless entry.tools.key?(name)
          end
          (config.require_approval + config.policy_exceptions).each do |name|
            next if allowed.include?(name)

            report.error(path, "#{name} is not an allowed tool of #{entry.name}")
          end
          allowed.each do |name|
            next unless entry.tools.key?(name)
            next if entry.contracts.key?(name)

            report.error("#{path}/allow", "#{entry.name}.#{name} has no OpenAPPA contract in the catalog")
          end
          check_constraints(entry, config, allowed, path, report)
        end

        sig do
          params(entry: CatalogEntry, config: Schema::McpToolConfig, allowed: T::Array[String], path: String,
                 report: Report).void
        end
        def self.check_constraints(entry, config, allowed, path, report)
          config.constraints.each do |tool, params|
            unless tool == "*" || allowed.include?(tool)
              report.error("#{path}/constraints", "#{entry.name} has no tool #{tool}")
            end
            params.each_key do |param|
              next if entry.constraints_schema.key?(param)

              report.error("#{path}/constraints/#{tool}", "#{entry.name} does not allow constraining #{param}")
            end
          end
        end

        sig { params(manifest: Schema::AgentManifest, report: Report).void }
        def self.check_scripts(manifest, report)
          manifest.tools.scripts.each_with_index do |script, i|
            path = "#/spec/tools/scripts/#{i}"
            report.error("#{path}/path", "#{script.path} does not exist") unless File.file?(script.source_path)
            script.credentials.each do |c|
              cred = manifest.credentials.find { |d| d.name == c }
              if cred.nil?
                report.error("#{path}/credentials", "unknown credential #{c}")
              elsif cred.require_approval
                # Scripts run without an approval of their own, so a gated lease could never be issued.
                report.error("#{path}/credentials", "credential #{c} requires approval; a script cannot receive it")
              end
            end
          end
        end

        sig { params(manifest: Schema::AgentManifest, report: Report).void }
        def self.check_skills(manifest, report)
          seen = T.let({}, T::Hash[String, Integer])
          manifest.skills.each_with_index do |skill, i|
            path = "#/spec/skills/#{i}"
            unless File.file?(skill.source_path)
              report.error(path, "skill #{skill.path} does not resolve (looked at #{skill.source_path})")
              next
            end
            if skill.description.empty?
              report.warning(path,
                             "skill #{skill.path} has no description in its front matter")
            end
            if seen.key?(skill.name)
              report.error(path,
                           "skill name #{skill.name} is also used by skill #{seen[skill.name]}")
            end
            seen[skill.name] = i
          end
        end

        sig { params(manifest: Schema::AgentManifest, report: Report).void }
        def self.check_credentials(manifest, report)
          names = manifest.credentials.map(&:name)
          names.tally.each do |name, count|
            report.error("#/spec/credentials", "credential #{name} is declared #{count} times") if count > 1
          end
          in_sandbox = sandbox_credentials(manifest)
          manifest.credentials.each_with_index do |cred, i|
            CredentialRules.problems(cred, in_sandbox: in_sandbox.include?(cred.name)).each do |problem|
              report.error("#/spec/credentials/#{i}/#{problem.field}", problem.message)
            end
          end
          check_trigger_credentials(manifest, report)
        end

        # Names of the credentials a catalog server or script runs with.
        sig { params(manifest: Schema::AgentManifest).returns(T::Array[String]) }
        def self.sandbox_credentials(manifest)
          tools = manifest.tools
          (tools.mcp.flat_map(&:all_credentials) + tools.scripts.flat_map(&:credentials)).uniq
        end

        sig { params(manifest: Schema::AgentManifest, report: Report).void }
        def self.check_trigger_credentials(manifest, report)
          manifest.triggers.each_with_index do |trigger, i|
            next unless trigger.type == "database"

            cred = manifest.credentials.find { |c| c.name == trigger.config["credential"] }
            if cred.nil?
              report.error("#/spec/triggers/#{i}/credential", "unknown credential #{trigger.config['credential']}")
            elsif cred.engine != "database"
              report.error("#/spec/triggers/#{i}/credential", "credential #{cred.name} is not a database credential")
            end
          end
        end

        sig { params(manifest: Schema::AgentManifest, report: Report).void }
        def self.check_builtins(manifest, report)
          listed = manifest.tools.builtins || []
          unless manifest.subagents.enabled
            (listed & %w[spawn_subagent await_subagents]).each do |name|
              report.error("#/spec/tools/builtins", "#{name} is listed but subagents.enabled is false")
            end
          end
          return unless listed.include?("load_skill") && manifest.skills.empty?

          report.warning("#/spec/tools/builtins", "load_skill is listed but the agent has no skills")
        end
      end
    end
  end
end
