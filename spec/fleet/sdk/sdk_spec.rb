# typed: false
# frozen_string_literal: true

require "json"
require "stringio"
require "fleet/sdk"
require_relative "fixtures/edge_tools"

RSpec.describe Fleet::SDK do
  let(:fixtures) { File.expand_path("../sandbox/fixtures/scripts", __dir__) }
  let(:deploy_window) { File.join(fixtures, "deploy_window.rb") }

  describe ".introspect" do
    it "derives the manifest from the Sorbet sig and class macros" do
      entries = JSON.parse(described_class.introspect(deploy_window))
      expect(entries.size).to eq(1)
      entry = entries.first
      expect(entry["name"]).to eq("deploy_window")
      expect(entry["description"]).to eq("Return the deploy freeze status for a service.")
      expect(entry["timeout"]).to eq("10s")
      expect(entry["credentials"]).to eq(["kubernetes"])
      expect(entry["input_schema"]["required"]).to eq(["service"])
      expect(entry["input_schema"]["properties"]).to eq(
        "service" => { "type" => "string" },
        "at_time" => { "type" => %w[string null] },
        "window_hours" => { "type" => "integer" },
        "strict" => { "type" => "boolean" },
        "tags" => { "type" => "array", "items" => { "type" => "string" } }
      )
    end

    it "raises for a missing file" do
      expect { described_class.introspect("/nope/x.rb") }.to raise_error(Fleet::SDK::Error, /not found/)
    end
  end

  describe ".manifest_entry" do
    it "omits timeout and credentials when unset and snake-cases the name" do
      entry = described_class.manifest_entry(EdgeTools::FloatyTool)
      expect(entry).not_to have_key("timeout")
      expect(entry).not_to have_key("credentials")
      expect(entry["name"]).to eq("floaty_tool")
      expect(entry["description"]).to eq("floaty")
    end
  end

  describe ".run" do
    it "instantiates the tool and calls it with symbol keywords" do
      result = described_class.run(deploy_window, "deploy_window", { "service" => "payments", "strict" => true })
      expect(result[:frozen]).to be(true)
      expect(result[:window_hours]).to eq(2)
    end

    it "raises for an unknown tool" do
      expect { described_class.run(deploy_window, "nope", {}) }.to raise_error(Fleet::SDK::Error, /no tool named/)
    end
  end

  describe ".run_cli" do
    it "reads JSON from stdin and prints the result" do
      out = StringIO.new
      code = described_class.run_cli([deploy_window, "deploy_window"],
                                     stdin: StringIO.new('{"service": "api"}'), stdout: out)
      expect(code).to eq(0)
      expect(JSON.parse(out.string)).to include("service" => "api", "frozen" => false)
    end

    it "treats empty stdin as no arguments and reports errors as JSON" do
      out = StringIO.new
      code = described_class.run_cli([deploy_window, "deploy_window"], stdin: StringIO.new(""), stdout: out)
      expect(code).to eq(1)
      expect(JSON.parse(out.string)["error"]).to include("ArgumentError")
    end

    it "reports tool exceptions and non-object arguments" do
      out = StringIO.new
      described_class.run_cli([deploy_window, "deploy_window"], stdin: StringIO.new('{"service": ""}'), stdout: out)
      expect(JSON.parse(out.string)["error"]).to eq("ArgumentError: service required")
      out = StringIO.new
      described_class.run_cli([deploy_window, "deploy_window"], stdin: StringIO.new("[1]"), stdout: out)
      expect(JSON.parse(out.string)["error"]).to include("JSON object")
    end

    it "prints usage for bad argv" do
      expect { expect(described_class.run_cli([deploy_window])).to eq(2) }.to output(/usage/).to_stderr
    end
  end
end

RSpec.describe Fleet::SDK::Schema do
  let(:schema_for) { ->(klass) { described_class.input_schema(klass) } }

  it "handles floats, typed hashes and nilable arrays" do
    expect(schema_for.call(EdgeTools::FloatyTool)["properties"]).to eq(
      "ratio" => { "type" => "number" },
      "counts" => { "type" => "object", "additionalProperties" => { "type" => "integer" } },
      "ids" => { "type" => %w[array null], "items" => { "type" => "integer" } },
      "extra" => { "type" => "object" }
    )
  end

  it "handles unions, nilable booleans, nilable unions and nilable hashes" do
    props = schema_for.call(EdgeTools::UnionTool)["properties"]
    expect(props["either"]).to eq("anyOf" => [{ "type" => "integer" }, { "type" => "string" }])
    expect(props["maybe_flag"]).to eq("type" => %w[boolean null])
    expect(props["maybe_either"]).to eq("anyOf" => [{ "type" => "integer" }, { "type" => "string" },
                                                    { "type" => "null" }])
    expect(props["maybe_map"]).to eq("type" => %w[object null], "additionalProperties" => { "type" => "string" })
  end

  it "handles a signature with no parameters" do
    expect(schema_for.call(EdgeTools::EmptyTool)).to eq("type" => "object", "properties" => {})
  end

  it "wraps a nullable schema that has neither a scalar type nor anyOf" do
    expect(described_class.nullable_schema({ "enum" => [1] })).to eq("anyOf" => [{ "enum" => [1] },
                                                                                 { "type" => "null" }])
  end

  it "rejects untyped, positional, unsigned, symbol, bad-key and proc parameters" do
    error = Fleet::SDK::SchemaError
    expect { schema_for.call(EdgeTools::UntypedTool) }.to raise_error(error, /unsupported type/)
    expect { schema_for.call(EdgeTools::PositionalTool) }.to raise_error(error, /keyword/)
    expect { schema_for.call(EdgeTools::NoSigTool) }.to raise_error(error, /no Sorbet sig/)
    expect { schema_for.call(EdgeTools::SymbolTool) }.to raise_error(error, /unsupported type Symbol/)
    expect { schema_for.call(EdgeTools::BadKeysTool) }.to raise_error(error, /hash keys/)
    expect { schema_for.call(EdgeTools::ProcTool) }.to raise_error(error, /unsupported/)
  end
end

RSpec.describe Fleet::Tool do
  it "validates timeouts and parses durations" do
    expect { Class.new(described_class).timeout("soon") }.to raise_error(ArgumentError, /invalid duration/)
    expect(described_class.parse_duration("500ms")).to eq(0.5)
    expect(described_class.parse_duration("2m")).to eq(120.0)
    expect { described_class.parse_duration("x") }.to raise_error(ArgumentError)
  end

  it "snake-cases nested and acronym class names" do
    expect(EdgeTools::Outer::HTTPFetchTool.tool_name).to eq("http_fetch_tool")
    expect(Class.new(described_class).tool_name).to eq("")
  end
end
