# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/schema/agent_manifest"
require "fleet/controller/config"
require "fleet/controller/validator/report"

module Fleet
  module Controller
    class Validator
      # Design §5.4 step 4: agent.md exists, is bounded, has a procedure, and nothing in the
      # agent files looks like a secret.
      module PromptChecks
        extend T::Sig

        sig { params(manifest: Schema::AgentManifest, report: Report).void }
        def self.run(manifest, report)
          path = File.join(manifest.dir, manifest.instructions_path)
          unless File.file?(path)
            report.error(manifest.instructions_path, "instructions file does not exist")
            return
          end
          check_body(manifest, report)
          scan_secrets(manifest.instructions_path, File.read(path), report)
          scan_secrets("agent.yaml", File.read(File.join(manifest.dir, "agent.yaml")), report)
          manifest.skills.each do |skill|
            scan_secrets(skill.path, File.read(skill.source_path), report) if File.file?(skill.source_path)
          end
        end

        sig { params(manifest: Schema::AgentManifest, report: Report).void }
        def self.check_body(manifest, report)
          file = manifest.instructions_path
          body = manifest.instructions
          size = body.bytesize
          report.error(file, "instructions are empty") if body.strip.empty?
          if size > Config::INSTRUCTIONS_MAX_BYTES
            report.error(file, "instructions are #{size} bytes; the limit is #{Config::INSTRUCTIONS_MAX_BYTES}")
          end
          unless body.match?(/^#+ /)
            report.warning(file,
                           "instructions have no section headings; add a Procedure section")
          end
          name = manifest.instructions_meta["name"]
          return if name.nil? || name == manifest.agent.name

          report.error(file, "front matter name #{name} does not match metadata.name #{manifest.agent.name}")
        end

        sig { params(file: String, text: String, report: Report).void }
        def self.scan_secrets(file, text, report)
          Config::SECRET_PATTERNS.each do |label, pattern|
            next unless text.match?(pattern)

            report.error(file, "contains what looks like a #{label}; move it to a credential")
          end
        end
      end
    end
  end
end
