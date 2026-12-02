# typed: false
# frozen_string_literal: true

# Required into every process the e2e harness starts (via RUBYOPT), so that their logs,
# redirected to tmp/e2e/logs/*.log, are written line by line instead of in 8 KB blocks. The
# harness waits for startup lines in those logs and prints them when an example fails.
$stdout.sync = true
$stderr.sync = true
