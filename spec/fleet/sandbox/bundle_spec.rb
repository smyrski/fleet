# typed: false
# frozen_string_literal: true

require "fleet/sandbox/bundle"
require "support/sandbox_helpers"

RSpec.describe Fleet::Sandbox::Bundle do
  include SandboxHelpers

  let(:fixtures) { File.expand_path("fixtures", __dir__) }
  let(:bundle) { described_class.load(fixtures) }

  it "loads the plan from manifest.json and resolves scripts by manifest entry or convention" do
    expect(bundle.plan.agent.to_s).to eq("payments/k8s-alert-triage")
    expect(bundle.appa_toml).to eq(File.join(fixtures, "appa.toml"))
    scripts = bundle.scripts.to_h { |s| [s.name, [File.basename(s.path), s.language]] }
    expect(scripts).to eq("crash_signature" => ["crash_signature.py", "python"],
                          "slow" => ["crash_signature.py", "python"], "big" => ["crash_signature.py", "python"],
                          "boom" => ["crash_signature.py", "python"],
                          "deploy_window" => ["deploy_window.rb", "ruby"])
    expect(bundle.script_tool("slow").timeout_seconds).to eq(1)
    expect(bundle.script_tool("nope")).to be_nil
  end

  it "accepts a plan override and validates the manifest" do
    plan = bundle.plan.to_h.merge("bundle_hash" => "sha256:override")
    expect(described_class.load(fixtures, plan_json: plan.to_json).plan.bundle_hash).to eq("sha256:override")
    expect { described_class.load(scratch) }.to raise_error(described_class::Error, /no manifest.json/)
    File.write(File.join(scratch, "manifest.json"), "[]")
    expect { described_class.load(scratch) }.to raise_error(described_class::Error, /JSON object/)
    File.write(File.join(scratch, "manifest.json"), "{}")
    expect { described_class.load(scratch) }.to raise_error(described_class::Error, /no plan/)
  end

  it "fails for scripts without a file or with an unknown language" do
    plan = bundle.plan.to_h
    plan["tools"] = [{ "name" => "scripts__ghost", "description" => "d", "input_schema" => {}, "source" => "scripts" }]
    File.write(File.join(scratch, "manifest.json"), { "plan" => plan, "scripts" => "bogus" }.to_json)
    expect { described_class.load(scratch).scripts }.to raise_error(described_class::Error, /no script file/)
    File.write(File.join(scratch, "manifest.json"),
               { "plan" => plan, "scripts" => [{ "name" => "ghost", "path" => "x.sh" }, { "name" => 1 }] }.to_json)
    expect { described_class.load(scratch).scripts }
      .to raise_error(described_class::Error, /unsupported script language/)
  end

  it "looks up declared credentials by name" do
    expect(bundle.credential_specs(%w[loki]).first.engine).to eq("kv")
    expect { bundle.credential_specs(%w[nope]) }.to raise_error(described_class::Error, /not declared/)
  end
end
