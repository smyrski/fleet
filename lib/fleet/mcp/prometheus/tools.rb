# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "mcp"

module Fleet
  module MCP
    class Prometheus
      # The MCP tools of the prometheus service: each checks the call against the run's plan
      # (Prometheus#auth), applies the agent's `matcher` scope, and calls the API.
      module Tools
        extend T::Sig

        TENANT = T.let({ type: "string", description: "Tenant (X-Scope-OrgID) for Mimir, Thanos or Cortex" }.freeze,
                       T::Hash[Symbol, T.untyped])
        MATCHER = T.let({ type: "string", description: "A label matcher every selector must carry, e.g. " \
                                                       "namespace=\"payments\"" }.freeze, T::Hash[Symbol, T.untyped])
        TIME = "RFC3339, unix seconds, now, or a duration before now like 1h"

        SCHEMAS = T.let({
          "query" => {
            properties: { query: { type: "string", description: "PromQL expression" },
                          time: { type: "string", description: "Evaluation time: #{TIME} (default now)" },
                          tenant: TENANT, matcher: MATCHER },
            required: ["query"]
          },
          "query_range" => {
            properties: { query: { type: "string", description: "PromQL expression" },
                          start: { type: "string", description: "Start: #{TIME} (default 1h)" },
                          end: { type: "string", description: "End, same formats (default now)" },
                          step: { type: "string", description: "Resolution like 30s or 5m (default: about " \
                                                               "#{DEFAULT_POINTS} points; at most #{MAX_POINTS})" },
                          tenant: TENANT, matcher: MATCHER },
            required: ["query"]
          },
          "alerts" => {
            properties: { state: { type: "string", enum: %w[firing pending all], description: "Default firing" },
                          labels: { type: "object", additionalProperties: { type: "string" },
                                    description: "Exact label values to match, e.g. {\"severity\": \"critical\"}" },
                          tenant: TENANT, matcher: MATCHER }
          },
          "rules" => {
            properties: { type: { type: "string", enum: %w[alert record] },
                          name: { type: "string", description: "Substring of a rule or group name" },
                          tenant: TENANT, matcher: MATCHER }
          },
          "targets" => {
            properties: { pool: { type: "string", description: "Scrape pool or job" },
                          health: { type: "string", enum: %w[up down unknown any],
                                    description: "Which targets to list (default: all but up)" },
                          tenant: TENANT, matcher: MATCHER }
          },
          "series" => {
            properties: { match: { type: "array", items: { type: "string" },
                                   description: "Series selectors, e.g. [\"up{job=\\\"api\\\"}\"]" },
                          what: { type: "string", enum: %w[series label_names label_values],
                                  description: "Default series" },
                          label: { type: "string", description: "Label name, for label_values" },
                          start: { type: "string", description: "Start: #{TIME} (default 1h)" },
                          end: { type: "string", description: "End, same formats (default now)" },
                          limit: { type: "integer", description: "Maximum rows (default #{DEFAULT_LIMIT}, " \
                                                                 "max #{MAX_LIMIT})" },
                          tenant: TENANT, matcher: MATCHER }
          }
        }.freeze, T::Hash[String, T::Hash[Symbol, T.untyped]])

        DESCRIPTIONS = T.let({
          "query" => "Evaluate a PromQL expression at one instant",
          "query_range" => "Evaluate a PromQL expression over a time range",
          "alerts" => "List the alerts firing now",
          "rules" => "List alerting and recording rules",
          "targets" => "Summarize scrape target health",
          "series" => "Find series, label names or label values"
        }.freeze, T::Hash[String, String])

        CALLS = T.let({
          "query" => lambda { |p, a, auth, scope|
            p.query(query: a[:query].to_s, time: text(a[:time]), auth: auth, scope: scope)
          },
          "query_range" => lambda { |p, a, auth, scope|
            p.query_range(query: a[:query].to_s, start: text(a[:start]), stop: text(a[:end]), step: text(a[:step]),
                          auth: auth, scope: scope)
          },
          "alerts" => lambda { |p, a, auth, scope|
            p.alerts(state: text(a[:state]), labels: a[:labels].is_a?(Hash) ? a[:labels] : nil, auth: auth,
                     scope: scope)
          },
          "rules" => lambda { |p, a, auth, scope|
            p.rules(type: text(a[:type]), name: text(a[:name]), auth: auth, scope: scope)
          },
          "targets" => lambda { |p, a, auth, scope|
            p.targets(pool: text(a[:pool]), health: text(a[:health]), auth: auth, scope: scope)
          },
          "series" => lambda { |p, a, auth, scope|
            p.series(match: Array(a[:match]).map(&:to_s), what: text(a[:what]), label: text(a[:label]),
                     start: text(a[:start]), stop: text(a[:end]), limit: a[:limit]&.to_i, auth: auth, scope: scope)
          }
        }.freeze, T::Hash[String, T.proc.params(prometheus: Prometheus, args: T::Hash[Symbol, T.untyped], auth: Auth,
                                                scope: T.nilable(Scope)).returns(String)])

        sig { params(value: T.untyped).returns(T.nilable(String)) }
        def self.text(value)
          value&.to_s
        end

        sig { params(prometheus: Prometheus).returns(T::Array[T.class_of(::MCP::Tool)]) }
        def self.build(prometheus)
          CALLS.map do |name, call|
            ::MCP::Tool.define(name: name, description: DESCRIPTIONS.fetch(name),
                               input_schema: SCHEMAS.fetch(name)) do |server_context: nil, **args|
              prometheus.respond do
                auth = prometheus.auth(server_context, name, args)
                call.call(prometheus, args, auth, prometheus.scope(args))
              end
            end
          end
        end
      end
    end
  end
end
