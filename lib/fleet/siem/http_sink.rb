# typed: strict
# frozen_string_literal: true

require "json"
require "net/http"
require "uri"
require "sorbet-runtime"

module Fleet
  module Siem
    # Delivers a batch of SIEM records as one HTTP POST of newline-delimited JSON (one
    # record per line), the shape HTTP collectors take (Vector `http_server`, Fluent Bit
    # `http`, Logstash `http` with the json_lines codec, an OpenTelemetry Collector
    # `webhookevent` receiver). Any 2xx is delivery; anything else, or no answer within the
    # timeouts, raises Error and the exporter retries the same batch. Every record carries
    # its audit id, and the `Idempotency-Key` header names the batch's id range, so a
    # collector can drop a batch it already has.
    class HttpSink
      extend T::Sig

      class Error < StandardError; end

      CONTENT_TYPE = "application/x-ndjson"

      sig { returns(String) }
      attr_reader :url

      sig { params(url: String, token: T.nilable(String), timeout_ms: Integer).void }
      def initialize(url:, token: nil, timeout_ms: 10_000)
        @url = url
        @uri = T.let(URI(url), URI::Generic)
        @token = token
        @timeout_ms = timeout_ms
      end

      sig { params(records: T::Array[T::Hash[String, T.untyped]]).void }
      def deliver(records)
        request = Net::HTTP::Post.new(@uri)
        request["Content-Type"] = CONTENT_TYPE
        ids = records.map { |r| r["id"] }
        request["Idempotency-Key"] = "fleet-audit-#{ids.first}-#{ids.last}"
        request["Authorization"] = "Bearer #{@token}" if @token
        request.body = records.map { |r| "#{JSON.generate(r)}\n" }.join
        response = http.request(request)
        raise Error, "SIEM sink answered #{response.code}" unless response.is_a?(Net::HTTPSuccess)
      rescue SystemCallError, IOError, Timeout::Error, Net::HTTPBadResponse, OpenSSL::SSL::SSLError => e
        raise Error, "SIEM sink unreachable: #{e.class}: #{e.message}"
      end

      private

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
