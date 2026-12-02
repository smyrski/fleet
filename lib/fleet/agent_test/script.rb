# typed: strict
# frozen_string_literal: true

require "json"
require "sorbet-runtime"
require "fleet/contracts"
require "fleet/mcp/notion"
require "fleet/agent_test/case"
require "fleet/agent_test/matcher"

module Fleet
  module AgentTest
    # The scripted world one case runs in, apart from the model (FakeModel): the recorded
    # tool results, approvals and human replies, plus what the run did with them. Shared between the
    # fixture activities (on worker threads) and the runner, so every access is locked.
    #
    # Notion tools are served by the platform Notion server over an in-memory workspace:
    # write tools always go through it, so a write-up that does not satisfy its template
    # fails here exactly as it would in production; a matching fixture then only replaces
    # the result the model sees.
    class Script
      extend T::Sig

      NOTION = "notion"
      NOTION_WRITES = %w[create_writeup append_section].freeze

      # A page filed through the Notion server during the run.
      class Writeup < T::Struct
        const :template, String
        const :title, String
        const :url, String
      end

      # Stands in for the Notion REST client: pages live in memory and search matches titles.
      class FixtureClient < MCP::Notion::Client
        extend T::Sig

        sig { void }
        def initialize
          super(token: "fleet-test")
          @pages = T.let({}, T::Hash[String, T::Hash[String, T.untyped]])
        end

        sig { params(query: String, database_ids: T::Array[String], limit: Integer).returns(T::Array[T::Hash[String, T.untyped]]) }
        def search(query, database_ids: [], limit: 10)
          hits = @pages.values.select { |p| p["title"].to_s.downcase.include?(query.downcase) }
          hits.first(limit).map { |p| p.slice("id", "url", "title") }
        end

        sig { params(page_id: String).returns(T::Hash[String, T.untyped]) }
        def get_page(page_id)
          @pages.fetch(page_id) { raise Error, "page #{page_id} not found in the fleet test workspace" }
        end

        sig do
          params(database_id: String, properties: T::Hash[String, T.untyped],
                 children: T::Array[T::Hash[String, T.untyped]]).returns(T::Hash[String, T.untyped])
        end
        def create_page(database_id:, properties:, children:)
          id = "fixture-page-#{@pages.size + 1}"
          title = Array(properties.dig("title", "title")).map { |t| t.dig("text", "content") }.join
          @pages[id] = { "id" => id, "url" => "https://www.notion.so/#{id}", "title" => title,
                         "database_id" => database_id, "text" => "", "children" => children.size }
          { "id" => id, "url" => "https://www.notion.so/#{id}" }
        end

        sig { params(block_id: String, children: T::Array[T::Hash[String, T.untyped]]).returns(Integer) }
        def append_children(block_id, children)
          get_page(block_id)
          children.size
        end
      end

      sig { returns(T::Array[String]) }
      attr_reader :problems

      sig { returns(T::Array[Writeup]) }
      attr_reader :writeups

      # Calls no fixture answered when the script is not `strict` (a `fleet eval --mode
      # live` replay, where the model may call tools the recorded run never did).
      sig { returns(Integer) }
      def unreplayed
        @mutex.synchronize { @unreplayed }
      end

      sig do
        params(test_case: Case, run_id: String, templates: T::Hash[String, MCP::Notion::Template],
               strict: T::Boolean).void
      end
      def initialize(test_case, run_id:, templates:, strict: true)
        @strict = strict
        @unreplayed = T.let(0, Integer)
        @mutex = T.let(Mutex.new, Thread::Mutex)
        @fixtures = T.let(test_case.tools.map { |f| [f, false] }, T::Array[[Case::ToolFixture, T::Boolean]])
        @approvals = T.let(test_case.approvals.dup, T::Array[Case::Approval])
        @humans = T.let(test_case.humans.dup, T::Array[Case::HumanReply])
        @invoked = T.let({}, T::Hash[String, T::Hash[String, T.untyped]])
        @problems = T.let([], T::Array[String])
        @writeups = T.let([], T::Array[Writeup])
        @notion = T.let(notion_server(run_id, templates), MCP::Notion::Server)
      end

      sig { returns(T.nilable(Case::Approval)) }
      def next_approval
        @mutex.synchronize { @approvals.shift }
      end

      sig { returns(T.nilable(Case::HumanReply)) }
      def next_human
        @mutex.synchronize { @humans.shift }
      end

      # Arguments each call reached the sandbox with (pinned constraints included), by call id.
      sig { returns(T::Hash[String, T::Hash[String, T.untyped]]) }
      def invoked
        @mutex.synchronize { @invoked.dup }
      end

      sig { params(message: String).void }
      def problem(message)
        @mutex.synchronize { @problems << message }
      end

      # tool.invoke: Notion write validation, then the first matching fixture, then the
      # Notion workspace for Notion tools; anything else is an unmatched call.
      sig { params(input: Contracts::ToolInvokeInput).returns(Contracts::ToolInvokeOutput) }
      def invoke(input)
        call = input.call
        @mutex.synchronize { @invoked[call.id] = call.arguments }
        notion = input.tool.server == NOTION
        action = call.name.delete_prefix("#{NOTION}__")
        served = notion && NOTION_WRITES.include?(action) ? notion_call(action, call.arguments) : nil
        return served if served && served.status != Contracts::ToolStatus::OK

        fixture = take_fixture(call)
        return output(fixture.status, fixture.content, fixture.exit_code) if fixture
        return served if served
        return notion_call(action, call.arguments) if notion

        unmatched(call)
        output(Contracts::ToolStatus::ERROR, "fleet test: no fixture matches this call", nil)
      end

      private

      # An unanswered call fails a strict case; otherwise it is only counted.
      sig { params(call: Contracts::ToolCall).void }
      def unmatched(call)
        return problem("no fixture matches #{call.name} #{JSON.generate(call.arguments)}") if @strict

        @mutex.synchronize { @unreplayed += 1 }
      end

      # The platform Notion server over the in-memory workspace, one database per template.
      sig { params(run_id: String, templates: T::Hash[String, MCP::Notion::Template]).returns(MCP::Notion::Server) }
      def notion_server(run_id, templates)
        MCP::Notion::Server.new(client: FixtureClient.new, templates: templates,
                                databases: templates.keys.to_h { |n| [n, "fleet-test-#{n}"] },
                                platform: { "run_id" => run_id, "run_url" => "fleet-test://runs/#{run_id}" })
      end

      sig { params(call: Contracts::ToolCall).returns(T.nilable(Case::ToolFixture)) }
      def take_fixture(call)
        @mutex.synchronize do
          entry = @fixtures.find do |fixture, used|
            (!used || fixture.repeat) && fixture.tool == call.name &&
              Matcher.match?(fixture.arguments, fixture.patterns, call.arguments)
          end
          next nil if entry.nil?

          entry[1] = true
          entry[0]
        end
      end

      sig { params(action: String, args: T::Hash[String, T.untyped]).returns(Contracts::ToolInvokeOutput) }
      def notion_call(action, args)
        result = case action
                 when "create_writeup" then create_writeup(args)
                 when "append_section"
                   @notion.append_section(page_id: args["page_id"].to_s, template: args["template"].to_s,
                                          section: args["section"].to_s, content: args["content"])
                 when "search" then @notion.search(query: args["query"].to_s, limit: (args["limit"] || 10).to_i)
                 else @notion.fetch_page(page_id: args["page_id"].to_s)
                 end
        output(Contracts::ToolStatus::OK, JSON.pretty_generate(result), nil)
      rescue MCP::Notion::Template::ValidationError, MCP::Notion::Client::Error => e
        output(Contracts::ToolStatus::ERROR, e.message, nil)
      end

      sig { params(args: T::Hash[String, T.untyped]).returns(T::Hash[String, T.untyped]) }
      def create_writeup(args)
        template = args["template"].to_s
        fields = args["fields"]
        result = @notion.create_writeup(template: template, fields: fields.is_a?(Hash) ? fields : {})
        @mutex.synchronize { @writeups << Writeup.new(template: template, title: result["title"], url: result["url"]) }
        result
      end

      sig { params(status: String, content: String, exit_code: T.nilable(Integer)).returns(Contracts::ToolInvokeOutput) }
      def output(status, content, exit_code)
        Contracts::ToolInvokeOutput.new(status: status, content: content, total_bytes: content.bytesize,
                                        exit_code: exit_code)
      end
    end
  end
end
