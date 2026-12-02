# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "yaml"

module Fleet
  module Schema
    # Splits a Markdown document into its YAML front matter and body (design §5.2).
    module FrontMatter
      extend T::Sig

      PATTERN = /\A---\s*\n(.*?)\n---\s*\n?(.*)\z/m

      class Document < T::Struct
        const :meta, T::Hash[String, T.untyped]
        const :body, String
      end

      # A document without a front matter block, or whose block is not a YAML mapping, is
      # returned whole with empty metadata.
      sig { params(text: String).returns(Document) }
      def self.parse(text)
        m = text.match(PATTERN)
        return Document.new(meta: {}, body: text) if m.nil?

        meta = begin
          YAML.safe_load(T.must(m[1]))
        rescue Psych::Exception
          nil
        end
        return Document.new(meta: {}, body: text) unless meta.is_a?(Hash)

        Document.new(meta: meta.transform_keys(&:to_s), body: T.must(m[2]))
      end
    end
  end
end
