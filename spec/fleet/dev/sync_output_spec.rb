# typed: false
# frozen_string_literal: true

RSpec.describe "fleet/dev/sync_output" do # rubocop:disable RSpec/DescribeClass -- a load-time side effect
  it "makes standard output and error unbuffered" do
    out = $stdout.sync
    err = $stderr.sync
    $stdout.sync = false
    $stderr.sync = false
    load File.expand_path("../../../lib/fleet/dev/sync_output.rb", __dir__)
    expect([$stdout.sync, $stderr.sync]).to eq([true, true])
  ensure
    $stdout.sync = out
    $stderr.sync = err
  end
end
