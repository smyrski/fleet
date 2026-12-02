# typed: strict
# frozen_string_literal: true

require "json"
require "net/http"
require "uri"
require "sorbet-runtime"

module Fleet
  module MCP
    module Notion
      # Thin Notion REST client (no SDK gem): search, read a page as text, create a page in
      # a database, append blocks. The token never appears in errors or logs.
      class Client
        extend T::Sig

        API = "https://api.notion.com/v1"
        VERSION = "2022-06-28"

        class Error < StandardError; end

        sig { params(token: String, api: String, open_timeout: Integer, read_timeout: Integer).void }
        def initialize(token:, api: API, open_timeout: 5, read_timeout: 30)
          @token = token
          @api = api
          @open_timeout = open_timeout
          @read_timeout = read_timeout
        end

        sig { params(query: String, database_ids: T::Array[String], limit: Integer).returns(T::Array[T::Hash[String, T.untyped]]) }
        def search(query, database_ids: [], limit: 10)
          body = { "query" => query, "page_size" => limit, "filter" => { "property" => "object", "value" => "page" } }
          results = request(:post, "/search", body).fetch("results", [])
          unless database_ids.empty?
            results = results.select do |r|
              database_ids.include?(r.dig("parent", "database_id").to_s)
            end
          end
          results.map { |r| { "id" => r["id"], "url" => r["url"], "title" => page_title(r) } }
        end

        # Page properties as a hash plus its blocks flattened to text.
        sig { params(page_id: String).returns(T::Hash[String, T.untyped]) }
        def get_page(page_id)
          page = request(:get, "/pages/#{page_id}")
          blocks = request(:get, "/blocks/#{page_id}/children?page_size=100").fetch("results", [])
          { "id" => page["id"], "url" => page["url"], "title" => page_title(page), "text" => blocks_to_text(blocks) }
        end

        sig do
          params(database_id: String, properties: T::Hash[String, T.untyped],
                 children: T::Array[T::Hash[String, T.untyped]]).returns(T::Hash[String, T.untyped])
        end
        def create_page(database_id:, properties:, children:)
          first = children.first(100)
          rest = children.drop(100) # Notion caps children per request
          page = request(:post, "/pages", { "parent" => { "database_id" => database_id }, "properties" => properties,
                                            "children" => first })
          rest.each_slice(100) { |slice| append_children(page.fetch("id"), slice) }
          { "id" => page["id"], "url" => page["url"] }
        end

        sig { params(block_id: String, children: T::Array[T::Hash[String, T.untyped]]).returns(Integer) }
        def append_children(block_id, children)
          children.each_slice(100) { |slice| request(:patch, "/blocks/#{block_id}/children", { "children" => slice }) }
          children.size
        end

        private

        sig do
          params(method: Symbol, path: String, body: T.nilable(T::Hash[String, T.untyped]))
            .returns(T::Hash[String, T.untyped])
        end
        def request(method, path, body = nil)
          uri = URI("#{@api}#{path}")
          req = case method
                when :get then Net::HTTP::Get.new(uri)
                when :post then Net::HTTP::Post.new(uri)
                else Net::HTTP::Patch.new(uri)
                end
          req["Authorization"] = "Bearer #{@token}"
          req["Notion-Version"] = VERSION
          req["Content-Type"] = "application/json"
          req.body = JSON.generate(body) if body
          http_opts = { use_ssl: uri.scheme == "https", open_timeout: @open_timeout, read_timeout: @read_timeout }
          res = Net::HTTP.start(uri.host, uri.port, **http_opts) { |h| h.request(req) }
          parsed = JSON.parse(res.body.to_s)
          unless res.code.start_with?("2")
            raise Error,
                  "Notion #{res.code}: #{parsed['message'] || parsed['code'] || 'request failed'}"
          end

          parsed
        rescue JSON::ParserError
          raise Error, "Notion returned a non-JSON response (#{path})"
        end

        sig { params(page: T::Hash[String, T.untyped]).returns(String) }
        def page_title(page)
          props = page.fetch("properties", {})
          title_prop = props.values.find { |p| p.is_a?(Hash) && p["type"] == "title" }
          Array(title_prop && title_prop["title"]).map { |t| t.dig("text", "content").to_s }.join
        end

        sig { params(blocks: T::Array[T::Hash[String, T.untyped]]).returns(String) }
        def blocks_to_text(blocks)
          blocks.map do |b|
            type = b["type"].to_s
            text = Array(b.dig(type, "rich_text")).map { |t| t.dig("text", "content").to_s }.join
            case type
            when /^heading/ then "\n## #{text}"
            when "bulleted_list_item", "numbered_list_item" then "- #{text}"
            when "code" then "```\n#{text}\n```"
            when "divider" then "---"
            else text
            end
          end.join("\n")
        end
      end
    end
  end
end
