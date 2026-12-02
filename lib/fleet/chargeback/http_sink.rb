# typed: strict
# frozen_string_literal: true

require "json"
require "net/http"
require "openssl"
require "uri"
require "sorbet-runtime"
require "fleet/chargeback/feed"
require "fleet/chargeback/report"

module Fleet
  module Chargeback
    # Delivers one closed statement per HTTP POST to the finance system's endpoint: the
    # statement's JSON document (`application/json`), or with format `csv` its lines as CSV
    # (`text/csv`). Headers name the statement so a receiver can deduplicate:
    # `Idempotency-Key` (the same on every delivery of the statement), `X-Fleet-Statement`
    # (`<period>/<team>`) and `X-Fleet-Statement-Digest` (SHA-256 of the JSON document). Any
    # 2xx is delivery, and so is 409 Conflict, which receivers commonly answer for a key they
    # already hold; anything else, or no answer within the timeouts, raises Error and the
    # exporter tries the same statement again later.
    class HttpSink
      extend T::Sig

      class Error < StandardError; end

      CONTENT_TYPES = T.let({ "json" => "application/json", "csv" => "text/csv" }.freeze, T::Hash[String, String])

      sig { returns(String) }
      attr_reader :url

      sig { params(url: String, token: T.nilable(String), format: String, timeout_ms: Integer).void }
      def initialize(url:, token: nil, format: "json", timeout_ms: 10_000)
        @url = url
        @uri = T.let(URI(url), URI::Generic)
        @token = token
        @format = format
        @timeout_ms = timeout_ms
      end

      sig { params(entry: Entry).void }
      def deliver(entry)
        response = http.request(request(entry))
        return if response.is_a?(Net::HTTPSuccess) || response.is_a?(Net::HTTPConflict)

        raise Error, "chargeback destination answered #{response.code}"
      rescue SystemCallError, IOError, Timeout::Error, Net::HTTPBadResponse, OpenSSL::SSL::SSLError => e
        raise Error, "chargeback destination unreachable: #{e.class}: #{e.message}"
      end

      private

      sig { params(entry: Entry).returns(Net::HTTP::Post) }
      def request(entry)
        statement = entry.statement
        request = Net::HTTP::Post.new(@uri)
        request["Content-Type"] = CONTENT_TYPES.fetch(@format)
        request["Idempotency-Key"] = statement.idempotency_key
        request["X-Fleet-Statement"] = "#{statement.period}/#{statement.team}"
        request["X-Fleet-Statement-Digest"] = entry.digest
        request["Authorization"] = "Bearer #{@token}" if @token
        request.body = body(statement)
        request
      end

      sig { params(statement: Statement).returns(String) }
      def body(statement)
        return statement.to_json_document unless @format == "csv"

        Report.new(status: statement.status, from: statement.from, to: statement.to, period: statement.period,
                   statements: [statement]).to_csv
      end

      sig { returns(Net::HTTP) }
      def http
        http = Net::HTTP.new(@uri.host, @uri.port)
        http.use_ssl = @uri.scheme == "https"
        seconds = Rational(@timeout_ms, 1000)
        http.open_timeout = seconds
        http.read_timeout = seconds
        http.write_timeout = seconds
        http
      end
    end
  end
end
