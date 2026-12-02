# typed: strict
# frozen_string_literal: true

require "json"
require "sorbet-runtime"

module Fleet
  module Testing
    # A Rack stand-in for a SIEM's HTTP collector in end-to-end tests (docs/e2e.md): the
    # control worker's SIEM exporter (Fleet::Siem) posts NDJSON batches to it.
    #
    #   POST /ingest   NDJSON records; answered 200 and kept, or with the configured
    #                  failure status while the sink is "down" (nothing kept)
    #
    # Control endpoints, used by specs:
    #   GET  /_fake/events   {"events": [...], "batches": [{"idempotency_key", "ids"}],
    #                        "refused": n}, oldest first
    #   PUT  /_fake/mode     {"status": 503} to refuse every batch with that status,
    #                        {"status": 200} to accept again
    #   POST /_fake/reset    forget events and accept again
    #   GET  /_fake/health
    module FakeSiem
      class App
        extend T::Sig

        Env = T.type_alias { T::Hash[String, T.untyped] }
        RackResponse = T.type_alias { [Integer, T::Hash[String, String], T::Array[String]] }
        Record = T.type_alias { T::Hash[String, T.untyped] }

        sig { void }
        def initialize
          @mutex = T.let(Mutex.new, Mutex)
          @events = T.let([], T::Array[Record])
          @batches = T.let([], T::Array[Record])
          @refused = T.let(0, Integer)
          @status = T.let(200, Integer)
        end

        sig { returns(T::Hash[String, T.untyped]) }
        def snapshot
          @mutex.synchronize do
            JSON.parse(JSON.generate({ "events" => @events, "batches" => @batches, "refused" => @refused }))
          end
        end

        sig { params(env: Env).returns(RackResponse) }
        def call(env)
          method = env["REQUEST_METHOD"].to_s
          path = env["PATH_INFO"].to_s
          return control(method, path, env) if path.start_with?("/_fake/")
          return json(404, { "error" => "fake-siem: no route for #{method} #{path}" }) unless
            method == "POST" && path == "/ingest"

          ingest(env)
        end

        private

        sig { params(env: Env).returns(RackResponse) }
        def ingest(env)
          records = T.unsafe(env["rack.input"]).read.to_s.lines.map(&:strip).reject(&:empty?).map { |l| JSON.parse(l) }
          @mutex.synchronize do
            next json(@status, { "error" => "fake-siem: down" }).tap { @refused += 1 } unless @status == 200

            @events.concat(records)
            @batches << { "idempotency_key" => env["HTTP_IDEMPOTENCY_KEY"], "ids" => records.map { |r| r["id"] } }
            json(200, { "accepted" => records.size })
          end
        rescue JSON::ParserError => e
          json(400, { "error" => "fake-siem: #{e.message}" })
        end

        sig { params(method: String, path: String, env: Env).returns(RackResponse) }
        def control(method, path, env)
          case [method, path]
          when ["GET", "/_fake/events"] then json(200, snapshot)
          when ["PUT", "/_fake/mode"]
            status = Integer(JSON.parse(T.unsafe(env["rack.input"]).read.to_s).fetch("status"))
            @mutex.synchronize { @status = status }
            json(200, { "status" => status })
          when ["POST", "/_fake/reset"]
            @mutex.synchronize do
              @events = []
              @batches = []
              @refused = 0
              @status = 200
            end
            json(200, { "reset" => true })
          when ["GET", "/_fake/health"] then json(200, { "ok" => true })
          else json(404, { "error" => "fake-siem: no route for #{method} #{path}" })
          end
        end

        sig { params(status: Integer, body: T.untyped).returns(RackResponse) }
        def json(status, body)
          [status, { "content-type" => "application/json" }, [JSON.generate(body)]]
        end
      end
    end
  end
end
