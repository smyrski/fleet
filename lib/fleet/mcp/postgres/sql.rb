# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"

module Fleet
  module MCP
    module Postgres
      # What the service reads from SQL text before sending it: only the statement's leading
      # keyword, past whitespace and comments. This is a cheap refusal of the obvious (a write
      # or transaction control sent to `query`, ANALYZE sent to `explain`), never the
      # guarantee: `query` runs in a READ ONLY transaction that is always rolled back, with a
      # read-only role, and one statement per call is enforced by the server itself (the
      # extended protocol refuses several).
      module Sql
        extend T::Sig

        # Statements `query` runs through a cursor (row cap and "N more").
        CURSOR = %w[SELECT WITH VALUES TABLE (].freeze
        # Statements `query` runs as they are (their output is small).
        DIRECT = %w[SHOW].freeze
        # Transaction control and session state: never through `execute`, which runs its one
        # statement in a transaction of its own and commits it.
        CONTROL = %w[BEGIN START COMMIT END ROLLBACK ABORT SAVEPOINT RELEASE PREPARE SET RESET DISCARD LISTEN
                     UNLISTEN].freeze

        # The statement's first keyword, upper-cased ("(" for a parenthesized query), or nil
        # when there is nothing but whitespace and comments.
        sig { params(sql: String).returns(T.nilable(String)) }
        def self.keyword(sql)
          rest = skip(sql)
          return nil if rest.empty?
          return "(" if rest.start_with?("(")

          rest[/\A[A-Za-z_]+/]&.upcase || rest[0]
        end

        # `sql` from its first token: leading whitespace, `--` comments and (nested) `/* */`
        # comments removed. An unterminated block comment leaves nothing.
        sig { params(sql: String).returns(String) }
        def self.skip(sql)
          rest = sql
          loop do
            rest = rest.lstrip
            if rest.start_with?("--")
              rest = rest.include?("\n") ? rest[(T.must(rest.index("\n")) + 1)..].to_s : ""
            elsif rest.start_with?("/*")
              rest = after_comment(rest)
            else
              return rest
            end
          end
        end

        # The text after the block comment `text` starts with; "" when it never closes.
        sig { params(text: String).returns(String) }
        def self.after_comment(text)
          depth = 0
          index = 0
          while index < text.length - 1
            pair = text[index, 2]
            if pair == "/*"
              depth += 1
              index += 2
            elsif pair == "*/"
              depth -= 1
              index += 2
              return text[index..].to_s if depth.zero?
            else
              index += 1
            end
          end
          ""
        end
        private_class_method :after_comment
      end
    end
  end
end
