# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "mcp"

module Fleet
  module MCP
    class Loki
      # The MCP tools of the loki service: each checks the call against the run's plan
      # (Loki#auth) and calls the API.
      module Tools
        extend T::Sig

        QUERY_SCHEMA = T.let({
          properties: {
            query: { type: "string", description: "LogQL query, e.g. {namespace=\"payments\"} |= \"error\"" },
            start: { type: "string", description: "Start of the range: RFC3339, unix seconds/nanos, or a relative " \
                                                  "duration like 1h (default 1h ago)" },
            end: { type: "string", description: "End of the range, same formats (default now)" },
            limit: { type: "integer", description: "Maximum lines (default #{DEFAULT_LIMIT}, max #{MAX_LIMIT})" },
            direction: { type: "string", enum: %w[forward backward], description: "Sort order (default backward)" },
            tenant: { type: "string", description: "Loki tenant (X-Scope-OrgID)" }
          },
          required: ["query"]
        }.freeze, T::Hash[Symbol, T.untyped])

        LABEL_SCHEMA = T.let({
          properties: {
            label: { type: "string", description: "Label name, e.g. namespace" },
            selector: { type: "string", description: "Optional stream selector to scope the lookup" },
            start: { type: "string", description: "Start of the range (default 1h ago)" },
            end: { type: "string", description: "End of the range (default now)" },
            tenant: { type: "string", description: "Loki tenant (X-Scope-OrgID)" }
          },
          required: ["label"]
        }.freeze, T::Hash[Symbol, T.untyped])

        LABELS_SCHEMA = T.let({
          properties: {
            selector: { type: "string", description: "Optional stream selector to scope the lookup" },
            start: { type: "string", description: "Start of the range (default 1h ago)" },
            end: { type: "string", description: "End of the range (default now)" },
            tenant: { type: "string", description: "Loki tenant (X-Scope-OrgID)" }
          }
        }.freeze, T::Hash[Symbol, T.untyped])

        SERIES_SCHEMA = T.let({
          properties: {
            match: { type: "array", items: { type: "string" }, description: "Stream selectors, e.g. {app=\"api\"}" },
            start: { type: "string", description: "Start of the range (default 1h ago)" },
            end: { type: "string", description: "End of the range (default now)" },
            limit: { type: "integer", description: "Maximum streams (default #{DEFAULT_LIMIT}, max #{MAX_LIMIT})" },
            tenant: { type: "string", description: "Loki tenant (X-Scope-OrgID)" }
          },
          required: ["match"]
        }.freeze, T::Hash[Symbol, T.untyped])

        sig { params(loki: Loki).returns(T::Array[T.class_of(::MCP::Tool)]) }
        def self.build(loki)
          query = define(loki, "query", "Run a LogQL range query and return matching log lines",
                         QUERY_SCHEMA) do |a, auth|
            loki.query(query: a[:query].to_s, start: a[:start], stop: a[:end], limit: a[:limit],
                       direction: a[:direction], auth: auth)
          end
          values = define(loki, "label_values", "List the values of a Loki label", LABEL_SCHEMA) do |a, auth|
            loki.label_values(name: a[:label].to_s, selector: a[:selector], start: a[:start], stop: a[:end],
                              auth: auth)
          end
          [query, values, *discovery(loki)]
        end

        # `labels` and `series`.
        sig { params(loki: Loki).returns(T::Array[T.class_of(::MCP::Tool)]) }
        def self.discovery(loki)
          names = define(loki, "labels", "List Loki label names in a time range", LABELS_SCHEMA) do |a, auth|
            loki.labels(selector: a[:selector], start: a[:start], stop: a[:end], auth: auth)
          end
          series = define(loki, "series", "List the Loki streams matching selectors", SERIES_SCHEMA) do |a, auth|
            loki.series(match: Array(a[:match]).map(&:to_s), start: a[:start], stop: a[:end], limit: a[:limit],
                        auth: auth)
          end
          [names, series]
        end

        sig do
          params(loki: Loki, name: String, description: String, schema: T::Hash[Symbol, T.untyped],
                 call: T.proc.params(args: T::Hash[Symbol, T.untyped], auth: Auth).returns(String))
            .returns(T.class_of(::MCP::Tool))
        end
        def self.define(loki, name, description, schema, &call)
          ::MCP::Tool.define(name: name, description: description,
                             input_schema: schema) do |server_context: nil, **args|
            loki.respond { call.call(args, loki.auth(server_context, name, args)) }
          end
        end
      end
    end
  end
end
