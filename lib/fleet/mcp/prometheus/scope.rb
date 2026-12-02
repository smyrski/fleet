# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"

module Fleet
  module MCP
    class Prometheus
      # A required label matcher (`namespace="payments"`) an agent may pin on the prometheus
      # tool service (its `matcher` argument). A query passes only when every vector selector
      # in it carries that exact equality matcher, in every `or` branch of its braces, so
      # each series the query reads lies inside the scope.
      #
      # The check reads PromQL with a small lexer and is conservative: anything it does not
      # understand (an unknown character, an unterminated string or brace, a malformed
      # matcher list) is refused, never let through. Function and aggregation names (an
      # identifier followed by `(`, or by `by`/`without`), keywords where a keyword can stand
      # (`and` after an operand, `bool` after a comparison; PromQL reads `by`, `offset` or `and`
      # in an operand's place as a metric name, and so does this check), the label lists of
      # `by`, `without`, `on`, `ignoring`, `group_left` and `group_right`, and everything
      # inside `[...]` (ranges, subquery steps) are not selectors; every other identifier is
      # a metric name.
      #
      # It narrows what the agent reads; it is not authorization. Prometheus has no per-series
      # access control, so the bound credential could read everything, and a recording rule
      # that aggregates across namespaces without the label is refused, not filtered.
      class Scope
        extend T::Sig

        class Error < StandardError; end

        Token = T.type_alias { [Symbol, String] }

        MATCHER = /\A\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*"([^"\\]*)"\s*\z/
        LEXER = %r{
          (?<space>\s+)
          | (?<comment>\#[^\n]*)
          | (?<string>"(?:[^"\\\n]|\\.)*"|'(?:[^'\\\n]|\\.)*'|`[^`]*`)
          | (?<number>(?:0[xX][0-9a-fA-F]+|(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?)
                      (?:(?:ms|[smhdwy])(?:\d+(?:ms|[smhdwy]))*)?)
          | (?<ident>[A-Za-z_:][A-Za-z0-9_:]*)
          | (?<op>=~|!~|!=|==|<=|>=|[-+*/%^=<>,(){}\[\]@:])
        }x
        LABEL_LISTS = %w[by without on ignoring group_left group_right].freeze
        KEYWORDS = %w[and or unless bool offset atan2 inf nan].freeze
        MATCH_OPS = %w[= != =~ !~].freeze
        COMPARISONS = %w[== != > < >= <=].freeze

        sig { returns(String) }
        attr_reader :label

        sig { returns(String) }
        attr_reader :value

        # `text` is one equality matcher: label="value" (no escapes in the value).
        sig { params(text: String).returns(Scope) }
        def self.parse(text)
          match = MATCHER.match(text)
          raise Error, "matcher must look like namespace=\"payments\", got #{text.inspect}" if match.nil?

          new(T.must(match[1]), T.must(match[2]))
        end

        sig { params(label: String, value: String).void }
        def initialize(label, value)
          @label = label
          @value = value
        end

        sig { returns(String) }
        def to_s
          %(#{@label}="#{@value}")
        end

        # The bare selector for this scope, for endpoints that take match[].
        sig { returns(String) }
        def selector
          "{#{self}}"
        end

        sig { params(labels: T.untyped).returns(T::Boolean) }
        def match?(labels)
          labels.is_a?(Hash) && labels[@label] == @value
        end

        # Raises Error naming the first selector outside the scope.
        sig { params(promql: String).void }
        def check!(promql)
          tokens = self.class.lex(promql)
          index = 0
          while index < tokens.size
            kind, text = T.must(tokens[index])
            index = case kind
                    when :ident then ident(tokens, index, text)
                    when :op then op(tokens, index, text)
                    else index + 1
                    end
          end
        end

        sig { params(promql: String).returns(T::Boolean) }
        def allows?(promql)
          check!(promql)
          true
        rescue Error
          false
        end

        sig { params(promql: String).returns(T::Array[Token]) }
        def self.lex(promql)
          tokens = T.let([], T::Array[Token])
          position = 0
          while position < promql.size
            match = LEXER.match(promql, position)
            if match.nil? || match.begin(0) != position
              raise Error, "cannot read the query at #{promql[position, 20].inspect}"
            end

            kind = %i[string number ident op].find { |name| match[name] }
            tokens << [kind, match[0].to_s] unless kind.nil?
            position = match.end(0)
          end
          tokens
        end

        private

        sig { params(tokens: T::Array[Token], index: Integer, text: String).returns(Integer) }
        def ident(tokens, index, text)
          following = tokens[index + 1]
          return braces(tokens, index + 1, text) if following == [:op, "{"]

          word = text.downcase
          after = if KEYWORDS.include?(word) || LABEL_LISTS.include?(word)
                    keyword(tokens, index, word)
                  elsif call?(following)
                    index + 1
                  end
          return after unless after.nil?

          raise Error, "#{text} has no #{self} matcher; every selector must carry it"
        end

        # The index after a keyword used as one, or nil when `word` is in an operand's place:
        # PromQL also reads `by`, `offset`, `and` and friends as metric names there.
        sig { params(tokens: T::Array[Token], index: Integer, word: String).returns(T.nilable(Integer)) }
        def keyword(tokens, index, word)
          before = index.zero? ? nil : tokens[index - 1]
          opens = tokens[index + 1] == [:op, "("]
          case word
          when "by", "without", "on", "ignoring" then opens ? skip_group(tokens, index + 1, "(", ")") : nil
          when "group_left", "group_right" then group_modifier(tokens, index, before, opens)
          when "bool" then before.nil? || !COMPARISONS.include?(before.last) || before.first != :op ? nil : index + 1
          when "and", "or", "unless", "atan2", "offset" then operand_end?(before) ? index + 1 : nil
          else index + 1 # inf, nan: numbers
          end
        end

        # group_left/group_right follow an on(...) or ignoring(...) list, with labels of their own or not.
        sig do
          params(tokens: T::Array[Token], index: Integer, before: T.nilable(Token), opens: T::Boolean)
            .returns(T.nilable(Integer))
        end
        def group_modifier(tokens, index, before, opens)
          return nil unless before == [:op, ")"]

          opens ? skip_group(tokens, index + 1, "(", ")") : index + 1
        end

        # A call, or an aggregation with its grouping first: sum by (job) (...).
        sig { params(following: T.nilable(Token)).returns(T::Boolean) }
        def call?(following)
          return false if following.nil?

          following == [:op, "("] || (following.first == :ident && %w[by without].include?(following.last.downcase))
        end

        sig { params(token: T.nilable(Token)).returns(T::Boolean) }
        def operand_end?(token)
          return false if token.nil?

          kind, text = token
          case kind
          when :number, :string then true
          when :ident then !KEYWORDS.include?(text.downcase) && !LABEL_LISTS.include?(text.downcase)
          else [")", "}", "]"].include?(text)
          end
        end

        sig { params(tokens: T::Array[Token], index: Integer, text: String).returns(Integer) }
        def op(tokens, index, text)
          case text
          when "{" then braces(tokens, index, nil)
          when "[" then skip_group(tokens, index, "[", "]")
          when "}", "]" then raise Error, "unbalanced #{text} in the query"
          else index + 1
          end
        end

        # Index after the group opened at `index`.
        sig { params(tokens: T::Array[Token], index: Integer, open: String, close: String).returns(Integer) }
        def skip_group(tokens, index, open, close)
          depth = 0
          (index...tokens.size).each do |pos|
            token = tokens.fetch(pos)
            depth += 1 if token == [:op, open]
            depth -= 1 if token == [:op, close]
            return pos + 1 if depth.zero?
          end
          raise Error, "unclosed #{open} in the query"
        end

        # Checks the matcher list opened at `index`; the index after its `}`.
        sig { params(tokens: T::Array[Token], index: Integer, name: T.nilable(String)).returns(Integer) }
        def braces(tokens, index, name)
          branches = T.let([[]], T::Array[T::Array[[String, String, String]]])
          pos = index + 1
          loop do
            token = tokens[pos]
            raise Error, "unclosed { in the query" if token.nil?
            return finish(branches, name, pos + 1) if token == [:op, "}"]

            pos = matcher(tokens, pos, branches)
          end
        end

        # The index after the separator or matcher at `pos`; an `or` starts a new branch.
        sig do
          params(tokens: T::Array[Token], pos: Integer, branches: T::Array[T::Array[[String, String, String]]])
            .returns(Integer)
        end
        def matcher(tokens, pos, branches)
          kind, text = tokens.fetch(pos)
          return pos + 1 if [kind, text] == [:op, ","]
          return branches.push([]).then { pos + 1 } if kind == :ident && text.casecmp?("or")
          raise Error, "unexpected #{text} in a matcher list" unless %i[ident string].include?(kind)

          item(tokens, pos, T.must(branches.last))
        end

        # One `label op "value"`, or a quoted metric name ({"http.requests"}), added to `branch`.
        sig { params(tokens: T::Array[Token], pos: Integer, branch: T::Array[[String, String, String]]).returns(Integer) }
        def item(tokens, pos, branch)
          kind, text = tokens.fetch(pos)
          op_kind, op = tokens[pos + 1] || [:end, ""]
          operator = op_kind == :op && MATCH_OPS.include?(op)
          return separated(tokens, pos + 1) if kind == :string && !operator

          value_kind, value = tokens[pos + 2] || [:end, ""]
          raise Error, "malformed matcher after #{text}" unless operator && value_kind == :string

          branch << [kind == :string ? unquote(text) : text, op, unquote(value)]
          separated(tokens, pos + 3)
        end

        # `pos`, when the item before it is followed by `,`, `or` or the closing brace.
        sig { params(tokens: T::Array[Token], pos: Integer).returns(Integer) }
        def separated(tokens, pos)
          kind, text = tokens[pos] || [:end, ""]
          return pos if ([",", "}"].include?(text) && kind == :op) || (kind == :ident && text.casecmp?("or"))

          raise Error, "expected , or } in a matcher list, got #{text.inspect}"
        end

        sig do
          params(branches: T::Array[T::Array[[String, String, String]]], name: T.nilable(String), after: Integer)
            .returns(Integer)
        end
        def finish(branches, name, after)
          return after if branches.all? { |matchers| matchers.include?([@label, "=", @value]) }

          raise Error, "#{name || 'a selector'} has no #{self} matcher; every selector must carry it"
        end

        # A string's content; one with escapes never equals a scope value, which has none.
        sig { params(text: String).returns(String) }
        def unquote(text)
          T.must(text[1...-1])
        end
      end
    end
  end
end
