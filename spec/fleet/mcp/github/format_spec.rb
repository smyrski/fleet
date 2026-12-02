# typed: false
# frozen_string_literal: true

require "fleet"

RSpec.describe Fleet::MCP::Github::Format do
  it "prints a pull request header even when GitHub leaves out its base or head" do
    header = described_class.pr_header({ "number" => 1, "title" => "t", "state" => "open" })
    expect(header).to include("state: open; author: -; - <- -", "mergeable: unknown (-)", "requested reviewers: -")
  end
end
