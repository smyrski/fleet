# typed: strict
# frozen_string_literal: true

# Loaded into every process `bin/dev` supervises (RUBYOPT=-r...): their output goes to a
# pipe, which Ruby would otherwise buffer, so log lines would show up late or only at exit.
$stdout.sync = true
$stderr.sync = true
