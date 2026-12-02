# typed: strict
# frozen_string_literal: true

require "tmpdir"
require "sorbet-runtime"
require "fleet/contracts"
require "fleet/schema/agent_manifest"
require "fleet/controller/appa"
require "fleet/controller/appa_cli"
require "fleet/controller/catalog"
require "fleet/controller/validator/report"

module Fleet
  module Controller
    class Validator
      # Design §5.4 step 5a: the information-flow policy. Every catalog contract the agent
      # uses is complete, the generated `appa.toml` builds, `appa describe --check` accepts
      # it and the agent's `tests/policy/` trajectories pass `appa replay`.
      module FlowChecks
        extend T::Sig

        POLICY_TESTS = "tests/policy"

        sig do
          params(manifest: Schema::AgentManifest, plan: Contracts::RunPlan, catalog: Catalog, dir: String,
                 appa: AppaCli, report: Report).void
        end
        def self.run(manifest, plan, catalog, dir:, appa:, report:) # rubocop:disable Metrics/ParameterLists
          check_contracts(plan, catalog, report)
          toml = generate(manifest, plan, catalog, report)
          run_cli(toml, dir, appa, report) unless toml.nil?
        end

        sig do
          params(manifest: Schema::AgentManifest, plan: Contracts::RunPlan, catalog: Catalog, report: Report)
            .returns(T.nilable(String))
        end
        def self.generate(manifest, plan, catalog, report)
          Appa.generate(plan, manifest, catalog)
        rescue Appa::Error => e
          report.error("#/spec/policy", e.message)
          nil
        end

        sig { params(plan: Contracts::RunPlan, catalog: Catalog, report: Report).void }
        def self.check_contracts(plan, catalog, report)
          plan.tools.each do |tool|
            next unless tool.source == "mcp"

            contract = Appa.catalog_contract(tool, catalog)
            next if contract.nil? # reported by ReferenceChecks

            Appa.contract_problems(contract, tool.risk).each do |problem|
              report.error("#/spec/tools", "OpenAPPA contract for #{tool.name} is incomplete: #{problem}")
            end
          end
        end

        sig { params(toml: String, dir: String, appa: AppaCli, report: Report).void }
        def self.run_cli(toml, dir, appa, report)
          unless appa.available?
            message = "#{appa.binary} not found; skipped `appa describe --check` and `appa replay` " \
                      "(install OpenAPPA #{AppaCli::PINNED_VERSION} at #{AppaCli::PINNED_COMMIT[0, 7]}; required in CI)"
            appa.required? ? report.error("appa.toml", message) : report.warning("appa.toml", message)
            return
          end
          Dir.mktmpdir("fleet-appa") do |tmp|
            config = File.join(tmp, "appa.toml")
            File.write(config, toml)
            described = appa.describe(config)
            report.error("appa.toml", "appa describe --check failed:\n#{described.output.strip}") unless described.ok
            replay(config, dir, appa, report)
          end
        end

        # `appa replay` reads every `.appa` file under the directory, recursively
        # (appa-runtime/src/replay.rs `trace_files`), and refuses a directory with none; the
        # grammar is documented in examples/k8s-alert-triage/tests/policy/basic.appa.
        sig { params(config: String, dir: String, appa: AppaCli, report: Report).void }
        def self.replay(config, dir, appa, report)
          tests = File.join(dir, POLICY_TESTS)
          if Dir.glob("**/*.appa", base: tests).none? { |f| File.file?(File.join(tests, f)) }
            report.warning(POLICY_TESTS, "no appa replay files; information-flow behavior is untested")
            return
          end
          replayed = appa.replay(config, tests)
          return if replayed.ok

          verb = replayed.exit_code == AppaCli::REPLAY_MISMATCH ? "failed" : "could not run"
          report.error(POLICY_TESTS, "appa replay #{verb}:\n#{replayed.output.strip}")
        end
      end
    end
  end
end
