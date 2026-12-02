# typed: false
# frozen_string_literal: true

require "fleet/schema/front_matter"

RSpec.describe Fleet::Schema::FrontMatter do
  it "splits front matter from the body" do
    doc = described_class.parse("---\nname: x\ndescription: Y\n---\nBody here\n")
    expect(doc.meta).to eq({ "name" => "x", "description" => "Y" })
    expect(doc.body).to eq("Body here\n")
  end

  it "returns the whole text when there is no front matter" do
    doc = described_class.parse("Just text\n")
    expect(doc.meta).to eq({})
    expect(doc.body).to eq("Just text\n")
  end

  it "ignores front matter that is not a mapping or not valid YAML" do
    expect(described_class.parse("---\n- a\n---\nbody").meta).to eq({})
    broken = described_class.parse("---\nname: [unclosed\n---\nbody")
    expect(broken.meta).to eq({})
    expect(broken.body).to start_with("---")
  end
end
