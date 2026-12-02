# typed: false
# frozen_string_literal: true

require "fleet/agent_test"

RSpec.describe Fleet::AgentTest::Matcher do
  let(:actual) { { "command" => "kubectl get pods", "limit" => 200, "fields" => { "a" => 1, "b" => [1, 2] } } }

  it "matches a deep subset of the arguments" do
    expect(described_class.match?({}, {}, actual)).to be(true)
    expect(described_class.match?({ "fields" => { "b" => [1, 2] } }, {}, actual)).to be(true)
    expect(described_class.match?({ "fields" => { "b" => [1] } }, {}, actual)).to be(false)
    expect(described_class.match?({ "missing" => 1 }, {}, actual)).to be(false)
    expect(described_class.match?({ "command" => { "x" => 1 } }, {}, actual)).to be(false)
  end

  it "matches patterns against strings and the JSON form of other values" do
    expect(described_class.match?({}, { "command" => /^kubectl get / }, actual)).to be(true)
    expect(described_class.match?({}, { "limit" => /\A200\z/, "fields" => /"a":1/ }, actual)).to be(true)
    expect(described_class.match?({}, { "command" => /delete/ }, actual)).to be(false)
    expect(described_class.match?({}, { "absent" => /.*/ }, actual)).to be(false)
  end
end
