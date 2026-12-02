# typed: strict
# frozen_string_literal: true

require "open3"
require "sorbet-runtime"

module Fleet
  module Controller
    # The OpenAPPA CLI as `fleet validate` uses it (design §5.4 step 5a, §9.6). Verified
    # against OpenAPPA v0.38.1 (appa-runtime/src/bin/appa.rs, describe.rs, replay.rs;
    # website/content/docs/validation.md):
    #
    #   appa describe --config appa.toml --adapter kagent --check
    #       exit 1 when the configuration does not load completely, else 0 (text only;
    #       describe has no --json). `--adapter` defaults to claude-code; Fleet's runtime
    #       serves the kagent adapter, so describe is told the same.
    #   appa replay --config appa.toml <dir>
    #       every `.appa` file under <dir>; exit 0 all passed, 1 an expectation did not
    #       match, 2 a step or file could not run (2 wins). `--json` would print one object
    #       per step plus a summary line; Fleet keeps the text report for people.
    #
    # Both commands load the whole config, and loading fails when an `[externals]` binding's
    # `token_env` is unset, even though neither command calls the external. So every
    # `APPA_*` variable the config names gets a placeholder unless the caller already set it.
    #
    # Output (stdout and stderr) is passed through verbatim. The binary is `appa` on PATH
    # unless FLEET_APPA_BIN names another; when it is missing the checks are skipped with a
    # warning locally and are an error when FLEET_REQUIRE_APPA=1, which CI sets on the job
    # that installs the pinned CLI.
    # Specs point `binary` at a stub script; nothing else in the controller runs `appa`.
    class AppaCli
      extend T::Sig

      PINNED_VERSION = "0.38.1"
      PINNED_COMMIT = "790a2de43bf0c56c490bff8d5f931ed61cab68ab"
      ADAPTER = "kagent"
      REPLAY_MISMATCH = 1
      BINARY_ENV = "FLEET_APPA_BIN"
      REQUIRE_ENV = "FLEET_REQUIRE_APPA"
      TOKEN_ENV = /^\s*token_env\s*=\s*"(APPA_[A-Z0-9_]+)"/
      TOKEN_PLACEHOLDER = "fleet-validate-offline"

      class Outcome < T::Struct
        const :ok, T::Boolean
        const :output, String
        const :exit_code, T.nilable(Integer), default: nil
      end

      sig { returns(String) }
      attr_reader :binary

      sig { params(env: T::Hash[String, T.nilable(String)]).returns(AppaCli) }
      def self.from_env(env = ENV.to_h)
        new(binary: env[BINARY_ENV] || "appa", required: env[REQUIRE_ENV] == "1", path: env["PATH"].to_s, env: env)
      end

      sig do
        params(binary: String, required: T::Boolean, path: String, env: T::Hash[String, T.nilable(String)]).void
      end
      def initialize(binary: "appa", required: false, path: "", env: {})
        @binary = binary
        @required = required
        @path = path
        @env = env
      end

      sig { returns(T::Boolean) }
      def required?
        @required
      end

      # The executable that would run, or nil when it cannot be found.
      sig { returns(T.nilable(String)) }
      def resolve
        return (executable?(@binary) ? @binary : nil) if @binary.include?(File::SEPARATOR)

        @path.split(File::PATH_SEPARATOR).map { |d| File.join(d, @binary) }.find { |p| executable?(p) }
      end

      sig { returns(T::Boolean) }
      def available?
        !resolve.nil?
      end

      sig { params(config: String).returns(Outcome) }
      def describe(config)
        run(config, ["describe", "--config", config, "--adapter", ADAPTER, "--check"])
      end

      sig { params(config: String, dir: String).returns(Outcome) }
      def replay(config, dir)
        run(config, ["replay", "--config", config, dir])
      end

      # The placeholder environment for the `APPA_*` token variables `config` names that the
      # caller has not set.
      sig { params(config: String).returns(T::Hash[String, String]) }
      def token_placeholders(config)
        text = File.file?(config) ? File.read(config) : ""
        text.scan(TOKEN_ENV).flatten.uniq.reject { |name| @env[name] }.to_h { |name| [name, TOKEN_PLACEHOLDER] }
      end

      private

      sig { params(path: String).returns(T::Boolean) }
      def executable?(path)
        File.file?(path) && File.executable?(path)
      end

      sig { params(config: String, args: T::Array[String]).returns(Outcome) }
      def run(config, args)
        output, status = T.unsafe(Open3).capture2e(token_placeholders(config), T.must(resolve), *args)
        Outcome.new(ok: status.success?, output: output, exit_code: status.exitstatus)
      end
    end
  end
end
