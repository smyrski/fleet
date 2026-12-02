# typed: false
# frozen_string_literal: true

require "fleet/control"

RSpec.describe Fleet::Control::Sandbox::Backend do
  it "is abstract" do
    expect { described_class.new }.to raise_error(RuntimeError, /abstract/)
  end

  it "has a backend per mode in the control namespace" do
    expect(Fleet::Control::Sandbox::LocalBackend::MODE).to eq("local")
    expect(Fleet::Control::Sandbox::KubernetesBackend::MODE).to eq("kubernetes")
  end
end
