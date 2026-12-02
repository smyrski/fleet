# typed: strict
# frozen_string_literal: true

require "json"
require "net/http"
require "uri"
require "sorbet-runtime"
require "mcp"
require "fleet/version"
require "fleet/mcp/run_context"

module Fleet
  module MCP
    # Platform tool service for Grafana Loki (design §9.2, ADR-0011). Tools, as the catalog
    # entry (lib/fleet/controller/catalog/loki.yaml) offers them:
    #   query         LogQL `query_range` with start/end/limit/direction; lines as text, capped
    #   label_values  `/loki/api/v1/label/<label>/values`, optionally narrowed by a selector
    #   labels        `/loki/api/v1/labels`: label names in a time range, optionally narrowed
    #   series        `/loki/api/v1/series`: the streams (label sets) matching selectors, capped
    # Configuration: LOKI_URL, LOKI_TENANT (the default X-Scope-OrgID). Mounted in the Rails
    # app at /mcp/loki, every call comes with the run's RunContext: the call is checked
    # against the run's plan (allowed tool, pinned `tenant`), and the bearer Loki gets is the
    # run's bound kv credential (catalog inject LOKI_TOKEN), leased here with the run's tool
    # token, so it never enters the sandbox. bin/fleet-mcp-loki serves the same tools over
    # stdio for local development, with LOKI_TOKEN from its own environment.
    class Loki
      extend T::Sig

      class Error < StandardError; end

      # The tenant and bearer of one call; the token is never printed.
      class Auth < T::Struct
        const :tenant, T.nilable(String)
        const :token, T.nilable(String)

        extend T::Sig

        sig { returns(String) }
        def inspect
          "#<Fleet::MCP::Loki::Auth tenant=#{tenant} token=[REDACTED]>"
        end
        alias to_s inspect
      end

      DEFAULT_LIMIT = 100
      MAX_LIMIT = 5000
      DEFAULT_MAX_BYTES = 65_536
      TIMEOUT = 30.0
      TOKEN_VAR = "LOKI_TOKEN"

      sig { params(url: String, tenant: T.nilable(String), token: T.nilable(String), max_bytes: Integer).void }
      def initialize(url:, tenant: nil, token: nil, max_bytes: DEFAULT_MAX_BYTES)
        @base = T.let(URI.parse(url.chomp("/")), URI::Generic)
        @tenant = tenant
        @token = token
        @max_bytes = max_bytes
      end

      sig { params(env: T::Hash[String, String]).returns(Loki) }
      def self.from_env(env = ENV.to_h)
        url = env["LOKI_URL"]
        raise Error, "LOKI_URL is required" if url.nil? || url.empty?

        new(url: url, tenant: env["LOKI_TENANT"], token: env["LOKI_TOKEN"],
            max_bytes: env.fetch("LOKI_MAX_BYTES", DEFAULT_MAX_BYTES.to_s).to_i)
      end

      sig { returns(::MCP::Server) }
      def server
        ::MCP::Server.new(name: "loki", version: Fleet::VERSION, tools: Tools.build(self))
      end

      # The tenant and bearer one call runs with. Behind the mount: the call is checked
      # against the run's plan first, the tenant is the one the call carries (the agent's pin
      # when it has one) or LOKI_TENANT, and the bearer is the run's leased credential. Over
      # stdio: the given tenant or LOKI_TENANT, and LOKI_TOKEN.
      sig { params(server_context: T.untyped, tool: String, args: T::Hash[Symbol, T.untyped]).returns(Auth) }
      def auth(server_context, tool, args)
        tenant = args[:tenant]&.to_s || @tenant
        context = RunContext.from(server_context)
        return Auth.new(tenant: tenant, token: @token) if context.nil?

        context.check!(tool, args)
        Auth.new(tenant: tenant, token: context.leases(tool, args).first&.value(TOKEN_VAR))
      end

      sig { params(block: T.proc.returns(String)).returns(::MCP::Tool::Response) }
      def respond(&block)
        ::MCP::Tool::Response.new([{ type: "text", text: block.call }])
      rescue Error, RunContext::Refused, Lease::Error => e
        ::MCP::Tool::Response.new([{ type: "text", text: e.message }], error: true)
      end

      # `stop` is the MCP tool's `end` argument (a Ruby keyword).
      sig do
        params(query: String, start: T.nilable(String), stop: T.nilable(String), limit: T.nilable(Integer),
               direction: T.nilable(String), auth: T.nilable(Auth)).returns(String)
      end
      def query(query:, start: nil, stop: nil, limit: nil, direction: nil, auth: nil) # rubocop:disable Metrics/ParameterLists
        params = range_params(start, stop).merge(
          "query" => query, "limit" => (limit || DEFAULT_LIMIT).clamp(1, MAX_LIMIT).to_s,
          "direction" => direction || "backward"
        )
        body = get("/loki/api/v1/query_range", params, auth || default_auth)
        cap(format_streams(body.dig("data", "result")))
      end

      sig do
        params(name: String, selector: T.nilable(String), start: T.nilable(String), stop: T.nilable(String),
               auth: T.nilable(Auth)).returns(String)
      end
      def label_values(name:, selector: nil, start: nil, stop: nil, auth: nil)
        raise Error, "invalid label name #{name.inspect}" unless name.match?(/\A[A-Za-z_][A-Za-z0-9_]*\z/)

        params = range_params(start, stop)
        params["query"] = selector unless selector.nil? || selector.empty?
        body = get("/loki/api/v1/label/#{name}/values", params, auth || default_auth)
        values = body["data"]
        values.is_a?(Array) ? cap(values.join("\n")) : ""
      end

      sig do
        params(selector: T.nilable(String), start: T.nilable(String), stop: T.nilable(String),
               auth: T.nilable(Auth)).returns(String)
      end
      def labels(selector: nil, start: nil, stop: nil, auth: nil)
        params = range_params(start, stop)
        params["query"] = selector unless selector.nil? || selector.empty?
        names = get("/loki/api/v1/labels", params, auth || default_auth)["data"]
        names.is_a?(Array) ? cap(names.join("\n")) : ""
      end

      # One line per stream, its labels sorted; at most `limit` streams.
      sig do
        params(match: T::Array[String], start: T.nilable(String), stop: T.nilable(String), limit: T.nilable(Integer),
               auth: T.nilable(Auth)).returns(String)
      end
      def series(match:, start: nil, stop: nil, limit: nil, auth: nil)
        selectors = match.map(&:strip).reject(&:empty?)
        raise Error, "series needs at least one stream selector, e.g. {app=\"api\"}" if selectors.empty?

        shown = (limit || DEFAULT_LIMIT).clamp(1, MAX_LIMIT)
        query = URI.encode_www_form(range_params(start, stop).to_a + selectors.map { |s| ["match[]", s] })
        streams = Array(get("/loki/api/v1/series", query, auth || default_auth)["data"]).grep(Hash)
        lines = streams.first(shown).map { |labels| stream(labels) }
        lines << "... #{streams.size - shown} more streams; narrow the selectors" if streams.size > shown
        cap(lines.join("\n"))
      end

      private

      sig { params(labels: T::Hash[T.untyped, T.untyped]).returns(String) }
      def stream(labels)
        "{#{labels.sort.map { |k, v| "#{k}=#{v.to_s.inspect}" }.join(', ')}}"
      end

      sig { returns(Auth) }
      def default_auth
        Auth.new(tenant: @tenant, token: @token)
      end

      sig { params(start: T.nilable(String), stop: T.nilable(String)).returns(T::Hash[String, String]) }
      def range_params(start, stop)
        now = Time.now
        { "start" => time_param(start, now - 3600, now), "end" => time_param(stop, now, now) }
      end

      # Accepts RFC3339, unix seconds or nanoseconds, "now", or a relative duration ("15m" or
      # "-15m", "2h", "1d").
      sig { params(value: T.nilable(String), default: Time, now: Time).returns(String) }
      def time_param(value, default, now)
        return nanos(default) if value.nil? || value.strip.empty?

        text = value.strip
        return nanos(now) if text == "now"

        if (m = text.match(/\A-?(\d+)([smhd])\z/))
          seconds = m[1].to_i * { "s" => 1, "m" => 60, "h" => 3600, "d" => 86_400 }.fetch(T.must(m[2]))
          return nanos(now - seconds)
        end
        return text if text.match?(/\A\d+(\.\d+)?\z/)

        nanos(Time.iso8601(text))
      rescue ArgumentError
        raise Error, "invalid time #{value.inspect}; use RFC3339, unix time, or a duration like 1h"
      end

      sig { params(time: Time).returns(String) }
      def nanos(time)
        (time.to_r * 1_000_000_000).to_i.to_s
      end

      sig { params(result: T.untyped).returns(String) }
      def format_streams(result)
        return "" unless result.is_a?(Array)

        lines = result.flat_map do |stream|
          next [] unless stream.is_a?(Hash)

          labels = (stream["stream"] || stream["metric"] || {}).map { |k, v| "#{k}=#{v}" }.join(",")
          Array(stream["values"]).map do |ts, line|
            [ts.to_s, "#{Time.at(Rational(ts.to_i, 1_000_000_000)).utc.iso8601(3)} {#{labels}} #{line}"]
          end
        end
        lines.sort_by(&:first).map(&:last).join("\n")
      end

      sig { params(text: String).returns(String) }
      def cap(text)
        return text if text.bytesize <= @max_bytes

        notice = "\n[truncated: #{text.bytesize} bytes total; narrow the query or lower the limit]"
        T.must(text.byteslice(0, @max_bytes)).scrub + notice
      end

      # `params` as a hash, or already encoded (repeated match[]).
      sig do
        params(path: String, params: T.any(T::Hash[String, String], String), auth: Auth)
          .returns(T::Hash[String, T.untyped])
      end
      def get(path, params, auth)
        uri = URI.parse("#{@base}#{path}")
        uri.query = params.is_a?(String) ? params : URI.encode_www_form(params)
        response = http(uri).request(request(uri, auth))
        unless response.code.start_with?("2")
          raise Error,
                "loki returned HTTP #{response.code}: #{response.body.to_s[0, 200]}"
        end

        body = JSON.parse(response.body.to_s)
        raise Error, "loki returned a non-object body" unless body.is_a?(Hash)

        body
      rescue SystemCallError, IOError, Timeout::Error, JSON::ParserError => e
        raise Error, "loki request failed: #{e.class}: #{e.message}"
      end

      sig { params(uri: URI::Generic, auth: Auth).returns(Net::HTTP::Get) }
      def request(uri, auth)
        request = Net::HTTP::Get.new(uri)
        request["Accept"] = "application/json"
        tenant = auth.tenant
        token = auth.token
        request["X-Scope-OrgID"] = tenant unless tenant.nil?
        request["Authorization"] = "Bearer #{token}" unless token.nil?
        request
      end

      sig { params(uri: URI::Generic).returns(Net::HTTP) }
      def http(uri)
        connection = Net::HTTP.new(uri.host.to_s, uri.port)
        connection.use_ssl = uri.scheme == "https"
        connection.open_timeout = TIMEOUT
        connection.read_timeout = TIMEOUT
        connection
      end
    end
  end
end

# The tool definitions read the limits above.
require "fleet/mcp/loki/tools"
