# typed: false
# frozen_string_literal: true

require "open3"
require "fleet/controller/script_introspector"

RSpec.describe Fleet::Controller::ScriptIntrospector do
  subject(:introspector) { described_class.new(repo_root: "/repo") }

  let(:ok) { instance_double(Process::Status, success?: true) }
  let(:failed) { instance_double(Process::Status, success?: false, exitstatus: 1) }
  let(:output) do
    [{ "name" => "crash_signature", "description" => "Classify a crash.",
       "input_schema" => { "type" => "object", "properties" => { "logs" => { "type" => "string" } } } }].to_json
  end

  describe "#command_for" do
    it "picks the SDK command by extension" do
      expect(introspector.command_for("scripts/a.py")).to eq(["python3", "-m", "fleet.introspect", "scripts/a.py"])
      expect(introspector.command_for("scripts/b.rb"))
        .to eq(["ruby", "-r", "fleet/sdk", "-e", "puts Fleet::SDK.introspect(ARGV[0])", "scripts/b.rb"])
      expect { introspector.command_for("scripts/c.sh") }.to raise_error(described_class::Error, /unsupported/)
    end
  end

  describe "#env" do
    it "prepends the platform SDK paths" do
      expect(introspector.env["PYTHONPATH"]).to start_with("/repo/sdk/python")
      expect(introspector.env["RUBYLIB"]).to start_with("/repo/lib")
    end
  end

  describe "#introspect" do
    it "runs the command and parses the JSON array" do
      allow(Open3).to receive(:capture3).with(kind_of(Hash), "python3", "-m", "fleet.introspect", "s/a.py")
                                        .and_return([output, "", ok])
      tools = introspector.introspect("s/a.py")
      expect(tools.map(&:name)).to eq(["crash_signature"])
      expect(tools.first.description).to eq("Classify a crash.")
      expect(tools.first.input_schema["properties"]).to have_key("logs")
    end

    it "raises with stderr when the command fails" do
      allow(Open3).to receive(:capture3).and_return(["", "untyped parameter logs\n", failed])
      expect { introspector.introspect("s/a.py") }
        .to raise_error(described_class::Error, /introspection failed \(exit 1\): untyped parameter logs/)
    end
  end

  describe "#parse" do
    it "rejects non-arrays, malformed entries and non-JSON" do
      expect { introspector.parse("p", "{}") }.to raise_error(described_class::Error, /not return a JSON array/)
      expect { introspector.parse("p", '[{"name": 1}]') }.to raise_error(described_class::Error, /missing name/)
      expect { introspector.parse("p", "nope") }.to raise_error(described_class::Error, /not JSON/)
    end

    it "defaults a missing description to an empty string" do
      tools = introspector.parse("p", '[{"name": "x", "input_schema": {}}]')
      expect(tools.first.description).to eq("")
    end
  end
end
