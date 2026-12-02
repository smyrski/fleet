# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"

module Fleet
  module MCP
    module Notion
      # Minimal Markdown-ish text to Notion blocks: fenced code, "- " bullets, blank-line
      # separated paragraphs. Rich text is chunked to Notion's per-object limit.
      module Markdown
        extend T::Sig

        TEXT_LIMIT = 2000

        sig { params(text: String).returns(T::Array[T::Hash[String, T.untyped]]) }
        def self.rich_text(text)
          text.scan(/.{1,#{TEXT_LIMIT}}/m).map { |chunk| { "type" => "text", "text" => { "content" => chunk } } }
        end

        sig { params(text: String).returns(T::Hash[String, T.untyped]) }
        def self.heading(text)
          { "object" => "block", "type" => "heading_2", "heading_2" => { "rich_text" => rich_text(text) } }
        end

        sig { params(text: String).returns(T::Hash[String, T.untyped]) }
        def self.paragraph(text)
          { "object" => "block", "type" => "paragraph", "paragraph" => { "rich_text" => rich_text(text) } }
        end

        sig { params(text: String).returns(T::Hash[String, T.untyped]) }
        def self.bullet(text)
          { "object" => "block", "type" => "bulleted_list_item",
            "bulleted_list_item" => { "rich_text" => rich_text(text) } }
        end

        sig { params(text: String).returns(T::Hash[String, T.untyped]) }
        def self.code(text)
          { "object" => "block", "type" => "code",
            "code" => { "language" => "plain text", "rich_text" => rich_text(text) } }
        end

        sig { returns(T::Hash[String, T.untyped]) }
        def self.divider
          { "object" => "block", "type" => "divider", "divider" => {} }
        end

        sig { params(text: String).returns(T::Array[T::Hash[String, T.untyped]]) }
        def self.blocks(text)
          Renderer.new.render(text)
        end

        # Line-by-line state machine kept out of Template to keep both classes small.
        class Renderer
          extend T::Sig

          sig { void }
          def initialize
            @blocks = T.let([], T::Array[T::Hash[String, T.untyped]])
            @paragraph = T.let([], T::Array[String])
            @code = T.let([], T::Array[String])
            @in_code = T.let(false, T::Boolean)
          end

          sig { params(text: String).returns(T::Array[T::Hash[String, T.untyped]]) }
          def render(text)
            text.each_line(chomp: true) { |line| consume(line) }
            flush_paragraph
            @blocks
          end

          private

          sig { params(line: String).void }
          def consume(line)
            if line.start_with?("```")
              toggle_code
            elsif @in_code
              @code << line
            elsif line.start_with?("- ")
              flush_paragraph
              @blocks << Markdown.bullet(line.delete_prefix("- "))
            elsif line.strip.empty?
              flush_paragraph
            else
              @paragraph << line
            end
          end

          sig { void }
          def toggle_code
            if @in_code
              @blocks << Markdown.code(@code.join("\n"))
              @code = []
            else
              flush_paragraph
            end
            @in_code = !@in_code
          end

          sig { void }
          def flush_paragraph
            return if @paragraph.empty?

            @blocks << Markdown.paragraph(@paragraph.join("\n"))
            @paragraph = []
          end
        end
      end
    end
  end
end
