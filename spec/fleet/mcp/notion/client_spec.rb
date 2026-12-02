# typed: false
# frozen_string_literal: true

require "fleet"

RSpec.describe Fleet::MCP::Notion::Client do
  subject(:client) { described_class.new(token: "secret-token") }

  let(:api) { "https://api.notion.com/v1" }
  let(:page) do
    { "id" => "p1", "url" => "https://notion.so/p1", "parent" => { "database_id" => "db1" },
      "properties" => { "Name" => { "type" => "title", "title" => [{ "text" => { "content" => "Hello" } }] } } }
  end

  it "sends auth and version headers and parses search results, filtering by database" do
    stub = stub_request(:post, "#{api}/search")
           .with(headers: { "Authorization" => "Bearer secret-token", "Notion-Version" => "2022-06-28" })
           .to_return(status: 200, body: { "results" => [page,
                                                         page.merge("parent" => { "database_id" => "other" })] }
                                 .to_json)
    expect(client.search("hello", database_ids: ["db1"]).map { |h| h["title"] }).to eq(["Hello"])
    expect(client.search("hello").size).to eq(2)
    expect(stub).to have_been_requested.twice
  end

  it "fetches a page with its blocks flattened to text" do
    stub_request(:get, "#{api}/pages/p1").to_return(status: 200, body: page.to_json)
    blocks = [
      { "type" => "heading_2", "heading_2" => { "rich_text" => [{ "text" => { "content" => "Summary" } }] } },
      { "type" => "paragraph", "paragraph" => { "rich_text" => [{ "text" => { "content" => "Pods restarted" } }] } },
      { "type" => "bulleted_list_item",
        "bulleted_list_item" => { "rich_text" => [{ "text" => { "content" => "a" } }] } },
      { "type" => "code", "code" => { "rich_text" => [{ "text" => { "content" => "x=1" } }] } },
      { "type" => "divider", "divider" => {} }
    ]
    stub_request(:get, "#{api}/blocks/p1/children?page_size=100").to_return(status: 200,
                                                                            body: { "results" => blocks }.to_json)
    out = client.get_page("p1")
    expect(out["title"]).to eq("Hello")
    expect(out["text"]).to eq("\n## Summary\nPods restarted\n- a\n```\nx=1\n```\n---")
  end

  it "creates a page and appends overflow children in slices of 100" do
    children = Array.new(150) do |i|
      { "type" => "paragraph", "paragraph" => { "rich_text" => [{ "text" => { "content" => i.to_s } }] } }
    end
    create = stub_request(:post, "#{api}/pages").with { |req| JSON.parse(req.body)["children"].size == 100 }
                                                .to_return(status: 200, body: page.to_json)
    append = stub_request(:patch, "#{api}/blocks/p1/children").with do |req|
      JSON.parse(req.body)["children"].size == 50
    end
                                                              .to_return(status: 200, body: {}.to_json)
    expect(client.create_page(database_id: "db1", properties: {},
                              children: children)).to eq({ "id" => "p1",
                                                           "url" => "https://notion.so/p1" })
    expect(create).to have_been_requested.once
    expect(append).to have_been_requested.once
  end

  it "raises a clean error on non-2xx and on non-JSON bodies without leaking the token" do
    stub_request(:post, "#{api}/search").to_return(status: 401, body: { "message" => "API token is invalid." }.to_json)
    expect { client.search("x") }.to raise_error(described_class::Error, "Notion 401: API token is invalid.")
    stub_request(:post, "#{api}/search").to_return(status: 500, body: "<html>")
    expect { client.search("x") }.to raise_error(described_class::Error, /non-JSON/)
    stub_request(:post, "#{api}/search").to_return(status: 403, body: { "code" => "restricted_resource" }.to_json)
    expect { client.search("x") }.to raise_error(described_class::Error, /restricted_resource/)
    stub_request(:post, "#{api}/search").to_return(status: 404, body: {}.to_json)
    expect { client.search("x") }.to raise_error(described_class::Error, /request failed/)
  end

  it "handles pages without a title property" do
    stub_request(:post, "#{api}/search").to_return(status: 200,
                                                   body: { "results" => [page.merge("properties" => {})] }.to_json)
    expect(client.search("x").first["title"]).to eq("")
  end
end
