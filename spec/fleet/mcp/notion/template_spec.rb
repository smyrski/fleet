# typed: false
# frozen_string_literal: true

require "fleet"

RSpec.describe Fleet::MCP::Notion::Template do
  let(:templates_dir) { File.expand_path("../../../../templates/notion", __dir__) }
  let(:template) { described_class.load_file(File.join(templates_dir, "investigation.yaml")) }
  let(:valid) do
    { "title" => "api pods OOM-killed", "service" => "payments-api", "severity" => "high",
      "alert" => "KubePodCrashLooping", "summary" => "Pods restarted.\n\nMemory limit hit.",
      "impact" => "5% errors for 12 minutes",
      "timeline" => ["12:00 alert fired", "12:03 rollback"], "evidence" => ["OOMKilled in kubectl describe"],
      "actions_taken" => ["rolled back v2.14 (approved by @oncall)"] }
  end

  it "loads a directory of templates keyed by name" do
    expect(described_class.load_dir(templates_dir).keys).to eq(["investigation"])
    expect(template.description).to match(/investigation/i)
  end

  it "generates an input schema with required fields, enums, and bullet arrays" do
    schema = template.input_schema
    expect(schema["required"]).to include("title", "service", "severity", "summary", "timeline")
    expect(schema["required"]).not_to include("alert", "root_cause")
    expect(schema["properties"]["severity"]["enum"]).to eq(%w[critical high medium low])
    expect(schema["properties"]["timeline"]["type"]).to eq("array")
    expect(schema["properties"]["summary"]["type"]).to eq("string")
  end

  describe "#validate!" do
    it "accepts valid input" do
      expect { template.validate!(valid) }.not_to raise_error
    end

    it "rejects missing required field, bad enum, missing section, and unknown keys" do
      expect do
        template.validate!(valid.merge("title" => ""))
      end.to raise_error(described_class::ValidationError, /'title'/)
      expect do
        template.validate!(valid.merge("severity" => "huge"))
      end.to raise_error(described_class::ValidationError, /one of/)
      expect do
        template.validate!(valid.except("summary"))
      end.to raise_error(described_class::ValidationError, /'summary'/)
      expect do
        template.validate!(valid.merge("bogus" => 1))
      end.to raise_error(described_class::ValidationError,
                         /unknown fields: bogus/)
    end
  end

  describe "#render" do
    it "renders title, properties, section blocks, and provenance" do
      out = template.render(valid, platform: { "run_url" => "https://fleet/runs/run_1", "run_id" => "run_1" })
      expect(out["title"]).to eq("payments-api: api pods OOM-killed")
      props = out["properties"]
      expect(props["title"]["title"].first["text"]["content"]).to eq("payments-api: api pods OOM-killed")
      expect(props["Service"]).to eq({ "select" => { "name" => "payments-api" } })
      expect(props["Status"]).to eq({ "select" => { "name" => "Draft" } })
      expect(props["Alert"]["rich_text"].first["text"]["content"]).to eq("KubePodCrashLooping")
      expect(props["Run"]).to eq({ "url" => "https://fleet/runs/run_1" })
      types = out["children"].map { |h| h["type"] }
      expected = %w[heading_2 paragraph paragraph heading_2 paragraph heading_2 bulleted_list_item bulleted_list_item
                    heading_2 bulleted_list_item heading_2 bulleted_list_item divider paragraph]
      expect(types).to eq(expected)
      expect(out["children"].last["paragraph"]["rich_text"].first["text"]["content"]).to include("run_id: run_1")
    end

    it "omits platform properties and provenance without platform data and skips empty optional fields" do
      out = template.render(valid.except("alert"))
      expect(out["properties"]).not_to have_key("Run")
      expect(out["properties"]).not_to have_key("Alert")
      expect(out["children"].map { |h| h["type"] }).not_to include("divider")
    end

    it "renders markdown-ish text: bullets, code fences, paragraphs, and chunks long text" do
      long = "x" * 4100
      input = valid.merge("summary" => "intro\n- a bullet\n- another\n```\ncode line\n```\n#{long}")
      out = template.render(input)
      summary_blocks = out["children"][1..5]
      expect(summary_blocks.map { |h| h["type"] })
        .to eq(%w[paragraph bulleted_list_item bulleted_list_item code paragraph])
      expect(summary_blocks.last["paragraph"]["rich_text"].size).to eq(3)
    end

    it "handles an unterminated code fence by keeping collected lines unflushed" do
      out = template.render(valid.merge("summary" => "```\nopen"))
      expect(out["children"][1]["type"]).to eq("heading_2") # summary produced no body blocks
    end
  end

  it "renders a single section by key and rejects unknown sections" do
    blocks = template.section_blocks_for("follow_ups", ["ask @owner"])
    expect(blocks.map { |h| h["type"] }).to eq(%w[heading_2 bulleted_list_item])
    expect(template.section_blocks_for("follow_ups", nil)).to eq([])
    expect do
      template.section_blocks_for("nope", "x")
    end.to raise_error(described_class::ValidationError, /unknown section/)
  end

  it "supports every property type and rejects unknown ones" do
    raw = { "name" => "t", "title" => "{{title}}",
            "fields" => { "title" => { "required" => true }, "when" => {}, "state" => {} },
            "properties" => { "When" => { "type" => "date", "from" => "when" },
                              "State" => { "type" => "status", "from" => "state" } },
            "sections" => [] }
    t = described_class.new(raw)
    out = t.render({ "title" => "T", "when" => "2026-10-31", "state" => "Open" })
    expect(out["properties"]["When"]).to eq({ "date" => { "start" => "2026-10-31" } })
    expect(out["properties"]["State"]).to eq({ "status" => { "name" => "Open" } })
    bad = described_class.new(raw.merge("properties" => { "X" => { "type" => "people", "from" => "title" } }))
    expect do
      bad.render({ "title" => "T" })
    end.to raise_error(described_class::ValidationError, /unsupported property type/)
  end
end
