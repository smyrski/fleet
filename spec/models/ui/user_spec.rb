# typed: false
# frozen_string_literal: true

require "rails_helper"

RSpec.describe Ui::User do
  let(:member) { described_class.new(id: "pat", via: "oidc", teams: ["payments"], groups: %w[payments oncall]) }

  it "sees only its teams unless it is a platform user" do
    expect(member.can_view?("payments")).to be(true)
    expect(member.can_view?("infra")).to be(false)
    expect(described_class.new(id: "operator", via: "password").can_view?("infra")).to be(true)
  end

  it "approves only within visible teams, matching approvers by id or group" do
    expect(member.can_approve?("infra", [])).to be(false)
    expect(member.can_approve?("payments", [])).to be(true)
    expect(member.can_approve?("payments", ["@oncall"])).to be(true)
    expect(member.can_approve?("payments", ["pat"])).to be(true)
    expect(member.can_approve?("payments", ["@leads"])).to be(false)
    expect(described_class.new(id: "operator", via: "password").can_approve?("infra", ["@leads"])).to be(true)
  end
end
