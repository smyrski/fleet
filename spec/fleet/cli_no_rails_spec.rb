# typed: false
# frozen_string_literal: true

require "open3"
require "fleet/cli"

# The CLI and the sandbox run without Rails. This guards against ActiveSupport methods
# (blank?, present?, exclude?, index_by, delegate, ...) leaking into lib/ via autocorrect
# or habit, which specs alone would not catch because the Rails suite loads ActiveSupport.
RSpec.describe Fleet::CLI do
  let(:root) { File.expand_path("../..", __dir__) }

  let(:forbidden) do
    [
      /Time\.zone/, /Time\.current/, /Date\.current/, /\.in_time_zone/, /\.blank\?/, /\.present\?/, /\.presence\b/,
      /\.exclude\?/, /\.index_by/, /\.index_with/, /\.compact_blank/, /\.pluck\(/, /^\s*delegate /,
      /\b\d+\.(seconds?|minutes?|hours?|days?)\b/, /\.from_now\b/, /\.ago\b/, /\.with_indifferent_access/,
      /\.deep_symbolize_keys/, /\.deep_stringify_keys/, /\.squish/, /\.try\(/, /\.in\?\(/
    ]
  end
  # Rails-only code lives in these paths and may use ActiveSupport freely.
  let(:rails_only) { %r{\Alib/fleet/(gateway|registry/active_record_store)} }

  it "loads lib/fleet in a clean process without ActiveSupport" do
    # aws-sdk-core is the brain's, loaded on its first STS call (Fleet::AwsCredentials::WebIdentity);
    # OpenTelemetry is loaded only by Fleet::Telemetry.setup when tracing is on.
    script = 'require "fleet"; abort("ActiveSupport was loaded") if defined?(ActiveSupport); ' \
             'abort("aws-sdk-core was loaded") if $LOADED_FEATURES.grep(/aws-sdk-core/).any? || defined?(Aws::STS); ' \
             'abort("opentelemetry was loaded") if $LOADED_FEATURES.grep(/opentelemetry/).any?; ' \
             'puts Fleet::Controller::Config.model_supports_tools?("anthropic/claude-sonnet-5-5")'
    out, err, status = Open3.capture3({ "RUBYOPT" => "" }, "ruby", "-I", File.join(root, "lib"), "-e", script,
                                      chdir: root)
    expect(status.success?).to be(true), "stderr: #{err}"
    expect(out.strip).to eq("true")
  end

  it "uses no ActiveSupport core extensions outside the Rails-only paths" do
    files = Dir.glob("{lib,sdk}/**/*.{rb,py}") + Dir.glob("bin/fleet*")
    offenders = files.grep_v(rails_only).flat_map do |file|
      File.readlines(file).map(&:scrub).each_with_index.filter_map do |line, i|
        hit = forbidden.find { |re| line.match?(re) }
        "#{file}:#{i + 1}: #{line.strip}" if hit && !line.lstrip.start_with?("#")
      end
    end
    expect(offenders).to eq([])
  end

  it "validates the example agent end to end through the real CLI and introspectors" do
    out, err, status = Open3.capture3("ruby", "bin/fleet", "validate", "examples/k8s-alert-triage", chdir: root)
    expect(status.success?).to be(true), "stdout: #{out}\nstderr: #{err}"
  end
end
