# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"

module Fleet
  module Controller
    class Validator
      # One finding. `path` is a JSON-pointer-ish location in agent.yaml or a file name.
      class Issue < T::Struct
        extend T::Sig

        const :path, String
        const :message, String
        const :severity, String # error | warning

        sig { returns(String) }
        def to_s
          "#{severity}: #{path}: #{message}"
        end
      end

      # Collects issues while the checks run.
      class Report
        extend T::Sig

        sig { returns(T::Array[Issue]) }
        attr_reader :issues

        sig { void }
        def initialize
          @issues = T.let([], T::Array[Issue])
        end

        sig { params(path: String, message: String).void }
        def error(path, message)
          @issues << Issue.new(path: path, message: message, severity: "error")
        end

        sig { params(path: String, message: String).void }
        def warning(path, message)
          @issues << Issue.new(path: path, message: message, severity: "warning")
        end

        sig { returns(T::Array[Issue]) }
        def errors
          @issues.select { |i| i.severity == "error" }
        end

        sig { returns(T::Array[Issue]) }
        def warnings
          @issues.select { |i| i.severity == "warning" }
        end
      end
    end
  end
end
