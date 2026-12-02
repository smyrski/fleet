# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/cli/doctor"
require "fleet/cli/run"
require "fleet/cli/validate"
require "fleet/cli/bundle"
require "fleet/cli/test"
require "fleet/cli/record"
require "fleet/cli/eval"
require "fleet/cli/agent"
require "fleet/cli/chargeback"

module Fleet
  module CLI
    extend T::Sig

    Command = T.type_alias { T.any(T.class_of(Doctor), T.class_of(Run), T.class_of(Validate), T.class_of(Bundle), T.class_of(Test), T.class_of(Record), T.class_of(Eval), T.class_of(Agent), T.class_of(Chargeback)) } # rubocop:disable Layout/LineLength

    COMMANDS = T.let(
      { "doctor" => Doctor, "run" => Run, "validate" => Validate, "bundle" => Bundle, "test" => Test,
        "record" => Record, "eval" => Eval, "agent" => Agent, "chargeback" => Chargeback }.freeze,
      T::Hash[String, Command]
    )

    sig { params(argv: T::Array[String]).returns(Integer) }
    def self.run(argv)
      name = argv.first
      command = COMMANDS[name.to_s]
      if command.nil?
        warn "usage: fleet <command> [options]\ncommands: #{COMMANDS.keys.join(', ')}"
        return 2
      end
      command.new.run(T.must(argv[1..]))
    end
  end
end
