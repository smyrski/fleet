# typed: false
# frozen_string_literal: true

require "fleet/mcp/postgres/sql"

RSpec.describe Fleet::MCP::Postgres::Sql do
  it "reads the leading keyword past whitespace and comments" do
    expect(described_class.keyword("select 1")).to eq("SELECT")
    expect(described_class.keyword("  -- note\n\twith x as (select 1) select * from x")).to eq("WITH")
    expect(described_class.keyword("/* a /* nested */ comment */ update t set a = 1")).to eq("UPDATE")
    expect(described_class.keyword("/**/Show TimeZone")).to eq("SHOW")
    expect(described_class.keyword("(select 1) union (select 2)")).to eq("(")
    expect(described_class.keyword(";")).to eq(";")
  end

  it "finds nothing in whitespace, comments, or an unterminated comment" do
    expect(described_class.keyword("")).to be_nil
    expect(described_class.keyword("  -- only a comment")).to be_nil
    expect(described_class.keyword("/* never closed select 1")).to be_nil
    expect(described_class.keyword("/* a /* b */ still open")).to be_nil
  end
end
