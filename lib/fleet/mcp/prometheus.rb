# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "mcp"
require "fleet/version"
require "fleet/mcp/run_context"
require "fleet/mcp/prometheus/scope"
require "fleet/mcp/prometheus/shape"
require "fleet/mcp/prometheus/times"
require "fleet/mcp/prometheus/client"
require "fleet/mcp/prometheus/select"

module Fleet
  module MCP
    # Platform tool service for Prometheus (design §9.2, ADR-0011 §2), read only, calling the
    # HTTP API v1 directly. Tools, as the catalog entry (lib/fleet/controller/catalog/
    # prometheus.yaml) offers them:
    #   query        instant query (/api/v1/query) as a compact table
    #   query_range  range query (/api/v1/query_range); the step is chosen or widened so a
    #                series has at most MAX_POINTS points
    #   alerts       alerts firing now (/api/v1/alerts), pending on request
    #   rules        alerting and recording rules (/api/v1/rules)
    #   targets      scrape health per pool, unhealthy targets listed (/api/v1/targets)
    #   series       series, label names or label values for match[] selectors in a time range
    #
    # Configuration: PROMETHEUS_URL (the API root, a path prefix included: a Mimir or Thanos
    # query frontend's `.../prometheus` works), PROMETHEUS_TENANT (a default X-Scope-OrgID,
    # sent only when set), PROMETHEUS_MAX_BYTES. Behind the mount (/mcp/prometheus) each call is
    # checked against the run's plan (allowed tool, pinned `tenant` and `matcher`), and
    # Prometheus gets the run's bound kv credential, leased here with the run's tool token:
    # `username` and `password` keys mean basic auth, a `token` key (or the one key, or the key
    # the credential's inject maps PROMETHEUS_TOKEN to) a bearer. Binding one is optional; an
    # agent that binds none calls Prometheus without auth. bin/fleet-mcp-prometheus serves the
    # same tools over stdio for local development, with PROMETHEUS_TOKEN or
    # PROMETHEUS_USERNAME/PROMETHEUS_PASSWORD from its own environment.
    class Prometheus
      extend T::Sig

      class Error < StandardError; end

      DEFAULT_MAX_BYTES = 32_768
      DEFAULT_POINTS = 60
      MAX_POINTS = 250
      DEFAULT_LIMIT = 100
      MAX_LIMIT = 1000
      MAX_TARGETS = 100
      QUERY_TIMEOUT = "25s"
      TOKEN_VAR = "PROMETHEUS_TOKEN"
      LABEL_NAME = /\A[A-Za-z_][A-Za-z0-9_]*\z/

      sig do
        params(url: String, tenant: T.nilable(String), token: T.nilable(String), username: T.nilable(String),
               password: T.nilable(String), max_bytes: Integer).void
      end
      def initialize(url:, tenant: nil, token: nil, username: nil, password: nil, max_bytes: DEFAULT_MAX_BYTES) # rubocop:disable Metrics/ParameterLists
        @default = T.let(Auth.new(tenant: tenant, token: token, username: username, password: password), Auth)
        @client = T.let(Client.new(url, @default), Client)
        @max_bytes = max_bytes
      end

      sig { params(env: T::Hash[String, String]).returns(Prometheus) }
      def self.from_env(env = ENV.to_h)
        url = env["PROMETHEUS_URL"]
        raise Error, "PROMETHEUS_URL is required" if url.nil? || url.empty?

        new(url: url, tenant: env["PROMETHEUS_TENANT"], token: env["PROMETHEUS_TOKEN"],
            username: env["PROMETHEUS_USERNAME"], password: env["PROMETHEUS_PASSWORD"],
            max_bytes: env.fetch("PROMETHEUS_MAX_BYTES", DEFAULT_MAX_BYTES.to_s).to_i)
      end

      sig { returns(::MCP::Server) }
      def server
        ::MCP::Server.new(name: "prometheus", version: Fleet::VERSION, tools: Tools.build(self))
      end

      # The tenant and credentials one call runs with. Behind the mount: the call is checked
      # against the run's plan first, the tenant is the call's (the agent's pin when it has
      # one) or PROMETHEUS_TENANT, and the credential is the run's lease, if it binds one.
      # Over stdio: the given tenant or PROMETHEUS_TENANT, and the server's own credentials.
      sig { params(server_context: T.untyped, tool: String, args: T::Hash[Symbol, T.untyped]).returns(Auth) }
      def auth(server_context, tool, args)
        tenant = args[:tenant]&.to_s || @default.tenant
        context = RunContext.from(server_context)
        return @default.with(tenant: tenant) if context.nil?

        context.check!(tool, args)
        lease = context.leases(tool, args).first
        return Auth.new(tenant: tenant) if lease.nil?

        fields = lease.fields
        return Auth.new(tenant: tenant, username: fields["username"], password: fields["password"]) if
          fields.key?("username") && fields.key?("password")

        Auth.new(tenant: tenant, token: fields["token"] || lease.value(TOKEN_VAR))
      end

      # The scope a call's `matcher` argument asks for, or nil.
      sig { params(args: T::Hash[Symbol, T.untyped]).returns(T.nilable(Scope)) }
      def scope(args)
        text = args[:matcher]
        text.nil? || text.to_s.strip.empty? ? nil : Scope.parse(text.to_s)
      end

      sig { params(block: T.proc.returns(String)).returns(::MCP::Tool::Response) }
      def respond(&block)
        ::MCP::Tool::Response.new([{ type: "text", text: block.call }])
      rescue Error, Scope::Error, Times::Error, RunContext::Refused, Lease::Error => e
        ::MCP::Tool::Response.new([{ type: "text", text: e.message }], error: true)
      end

      sig do
        params(query: String, time: T.nilable(String), auth: T.nilable(Auth), scope: T.nilable(Scope)).returns(String)
      end
      def query(query:, time: nil, auth: nil, scope: nil)
        scope&.check!(query)
        params = [["query", query], ["timeout", QUERY_TIMEOUT]]
        params << ["time", Times.at(time, 0, now).to_s] unless time.to_s.strip.empty?
        body = @client.get("/api/v1/query", params, auth)
        cap(with_warnings(body, Shape.instant(body["data"])))
      end

      # `stop` is the MCP tool's `end` argument (a Ruby keyword).
      sig do
        params(query: String, start: T.nilable(String), stop: T.nilable(String), step: T.nilable(String),
               auth: T.nilable(Auth), scope: T.nilable(Scope)).returns(String)
      end
      def query_range(query:, start: nil, stop: nil, step: nil, auth: nil, scope: nil) # rubocop:disable Metrics/ParameterLists
        scope&.check!(query)
        from, to = range(start, stop)
        grid, note = Times.grid(from, to, step, DEFAULT_POINTS, MAX_POINTS)
        params = [["query", query], ["start", from.to_s], ["end", to.to_s], ["step", grid.step.to_s],
                  ["timeout", QUERY_TIMEOUT]]
        body = @client.get("/api/v1/query_range", params, auth)
        data = body["data"].is_a?(Hash) ? body["data"] : {}
        text = Shape.matrix(Array(data["result"]), grid)
        cap(with_warnings(body, note.nil? ? text : "#{note}\n#{text}"))
      end

      sig do
        params(state: T.nilable(String), labels: T.nilable(T::Hash[T.untyped, T.untyped]), auth: T.nilable(Auth),
               scope: T.nilable(Scope)).returns(String)
      end
      def alerts(state: nil, labels: nil, auth: nil, scope: nil)
        wanted = state || "firing"
        exact = (labels || {}).to_h { |k, v| [k.to_s, v.to_s] }
        body = @client.get("/api/v1/alerts", [], auth)
        listed = Select.alerts(Array(body.dig("data", "alerts")).grep(Hash), wanted, exact, scope)
        cap(if listed.empty?
              "no #{"#{wanted} " unless wanted == 'all'}alerts match"
            else
              Shape.alerts(listed)
            end)
      end

      sig do
        params(type: T.nilable(String), name: T.nilable(String), auth: T.nilable(Auth), scope: T.nilable(Scope))
          .returns(String)
      end
      def rules(type: nil, name: nil, auth: nil, scope: nil)
        params = type.nil? ? [] : [["type", type]]
        body = @client.get("/api/v1/rules", params, auth)
        groups = Array(body.dig("data", "groups")).grep(Hash).filter_map do |group|
          kept = Array(group["rules"]).grep(Hash).filter_map { |rule| Select.rule(rule, group, type, name, scope) }
          group.merge("rules" => kept) unless kept.empty?
        end
        cap(groups.empty? ? "no rules match" : Shape.rules(groups))
      end

      sig do
        params(pool: T.nilable(String), health: T.nilable(String), auth: T.nilable(Auth), scope: T.nilable(Scope))
          .returns(String)
      end
      def targets(pool: nil, health: nil, auth: nil, scope: nil)
        body = @client.get("/api/v1/targets", [%w[state active]], auth)
        active = Select.targets(Array(body.dig("data", "activeTargets")).grep(Hash), pool, scope)
        cap(active.empty? ? "no targets match" : Shape.targets(active, Select.listed(active, health), MAX_TARGETS))
      end

      # rubocop:disable Metrics/ParameterLists
      sig do
        params(match: T::Array[String], what: T.nilable(String), label: T.nilable(String), start: T.nilable(String),
               stop: T.nilable(String), limit: T.nilable(Integer), auth: T.nilable(Auth), scope: T.nilable(Scope))
          .returns(String)
      end
      def series(match: [], what: nil, label: nil, start: nil, stop: nil, limit: nil, auth: nil, scope: nil)
        selectors = Select.selectors(match, scope)
        path = discovery_path(what || "series", label, selectors)
        from, to = range(start, stop)
        shown = (limit || DEFAULT_LIMIT).clamp(1, MAX_LIMIT)
        params = [["start", from.to_s], ["end", to.to_s], ["limit", (shown + 1).to_s]] +
                 selectors.map { |selector| ["match[]", selector] }
        body = @client.get(path, params, auth)
        rows = Array(body["data"]).map { |item| item.is_a?(Hash) ? Shape.labels(item) : item.to_s }
        cap(with_warnings(body, listing(rows, shown)))
      end
      # rubocop:enable Metrics/ParameterLists

      private

      sig { returns(Integer) }
      def now
        Time.now.to_i
      end

      sig { params(start: T.nilable(String), stop: T.nilable(String)).returns([Integer, Integer]) }
      def range(start, stop)
        current = now
        from = Times.at(start, current - 3600, current)
        to = Times.at(stop, current, current)
        raise Error, "end (#{to}) must be after start (#{from})" unless to > from

        [from, to]
      end

      sig { params(what: String, label: T.nilable(String), selectors: T::Array[String]).returns(String) }
      def discovery_path(what, label, selectors)
        case what
        when "series"
          raise Error, "series needs at least one match selector, e.g. up{job=\"api\"}" if selectors.empty?

          "/api/v1/series"
        when "label_names" then "/api/v1/labels"
        when "label_values"
          raise Error, "label_values needs a label name, got #{label.inspect}" unless label.to_s.match?(LABEL_NAME)

          "/api/v1/label/#{label}/values"
        else raise Error, "what must be series, label_names or label_values"
        end
      end

      sig { params(rows: T::Array[String], shown: Integer).returns(String) }
      def listing(rows, shown)
        return "none found" if rows.empty?

        lines = rows.first(shown)
        lines << "... more not shown; narrow the match selectors or the time range" if rows.size > shown
        lines.join("\n")
      end

      sig { params(body: T::Hash[String, T.untyped], text: String).returns(String) }
      def with_warnings(body, text)
        notes = Array(body["warnings"]).map { |w| "warning: #{w}" } + Array(body["infos"]).map { |i| "info: #{i}" }
        notes.empty? ? text : "#{notes.join("\n")}\n#{text}"
      end

      sig { params(text: String).returns(String) }
      def cap(text)
        return text if text.bytesize <= @max_bytes

        cut = T.must(text.byteslice(0, @max_bytes)).scrub
        cut = T.must(cut[0, cut.rindex("\n") || cut.size])
        "#{cut}\n[truncated: #{text.bytesize} bytes total; aggregate, narrow the selector or shorten the range]"
      end
    end
  end
end

# The tool definitions read the limits above.
require "fleet/mcp/prometheus/tools"
