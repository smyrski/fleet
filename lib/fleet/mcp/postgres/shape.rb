# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"

module Fleet
  module MCP
    module Postgres
      # Rows as the model reads them: a header of column names, then one line per row, values
      # separated by tabs in COPY's text format (a tab, newline, carriage return or backslash
      # in a value is escaped as \t, \n, \r, \\; NULL is \N). Values are the text Postgres
      # returned, never converted (a numeric or float stays exactly as the server printed it).
      # A long value is cut at MAX_CELL bytes, and the whole answer at the server's byte cap,
      # at a line boundary.
      module Shape
        extend T::Sig

        MAX_CELL = 2048
        NULL = "\\N"
        ESCAPES = T.let({ "\\" => "\\\\", "\t" => "\\t", "\n" => "\\n", "\r" => "\\r" }.freeze,
                        T::Hash[String, String])

        # A header line and the rows; `more` is how many rows were left out (nil: none, a
        # count, or "at least N" when counting stopped).
        sig do
          params(fields: T::Array[String], rows: T::Array[T::Array[T.nilable(String)]], more: T.nilable(String))
            .returns(String)
        end
        def self.table(fields, rows, more: nil)
          lines = [fields.map { |f| cell(f) }.join("\t")]
          rows.each { |row| lines << row.map { |v| cell(v) }.join("\t") }
          summary = "(#{rows.size} #{rows.size == 1 ? 'row' : 'rows'}"
          summary += more.nil? ? ")" : "; #{more} more not shown: narrow the query or raise max_rows)"
          lines << summary
          lines.join("\n")
        end

        sig { params(value: T.nilable(String)).returns(String) }
        def self.cell(value)
          return NULL if value.nil?

          text = value.gsub(/[\\\t\n\r]/, ESCAPES)
          return text if text.bytesize <= MAX_CELL

          "#{T.must(text.byteslice(0, MAX_CELL)).scrub('')}...[#{text.bytesize} bytes]"
        end

        # `text` within `max_bytes`, cut at the last whole line that fits, with a note.
        sig { params(text: String, max_bytes: Integer).returns(String) }
        def self.cap(text, max_bytes)
          return text if text.bytesize <= max_bytes

          notice = "\n[truncated: #{text.bytesize} bytes total; narrow the query or lower max_rows]"
          head = T.must(text.byteslice(0, [max_bytes - notice.bytesize, 0].max)).scrub("")
          cut = head.rindex("\n")
          (cut.nil? ? "" : head[0, cut].to_s) + notice
        end

        # A Postgres text array (`{1,2}`) of integers, as pg_blocking_pids prints it.
        sig { params(text: T.nilable(String)).returns(T::Array[Integer]) }
        def self.int_array(text)
          text.to_s.delete("{}").split(",").map { |v| Integer(v, 10) }
        end
      end
    end
  end
end
