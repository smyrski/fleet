# typed: strict
# frozen_string_literal: true

require "json"
require "sorbet-runtime"

module Fleet
  module Testing
    # A Rack stand-in for a finance system's statement intake in end-to-end tests
    # (docs/e2e.md): the control worker's chargeback push (Fleet::Chargeback) posts each
    # closed statement to it. Like a real intake it deduplicates by Idempotency-Key: every
    # delivery is logged, but a statement is booked once.
    #
    #   POST /statements   a statement (JSON); booked and answered 201, answered 200 for a
    #                      key already booked, or refused with the configured status
    #
    # Control endpoints, used by specs:
    #   GET  /_fake/statements  {"booked": [{"idempotency_key", "digest", "statement"}],
    #                           "deliveries": [{"idempotency_key", "status"}], "refused": n}
    #   PUT  /_fake/mode        {"status": 503} refuses every delivery with that status;
    #                           {"status": 200} accepts again; {"lose_replies": n} books the next
    #                           n deliveries but answers 504, as when a reply is lost on the way
    #   POST /_fake/reset       forget everything and accept again
    module FakeFinance
      class App
        extend T::Sig

        Env = T.type_alias { T::Hash[String, T.untyped] }
        RackResponse = T.type_alias { [Integer, T::Hash[String, String], T::Array[String]] }
        Record = T.type_alias { T::Hash[String, T.untyped] }

        sig { void }
        def initialize
          @mutex = T.let(Mutex.new, Mutex)
          @booked = T.let({}, T::Hash[String, Record])
          @deliveries = T.let([], T::Array[Record])
          @refused = T.let(0, Integer)
          @status = T.let(200, Integer)
          @lose_replies = T.let(0, Integer)
        end

        sig { returns(T::Hash[String, T.untyped]) }
        def snapshot
          @mutex.synchronize do
            JSON.parse(JSON.generate({ "booked" => @booked.values, "deliveries" => @deliveries,
                                       "refused" => @refused }))
          end
        end

        sig { params(env: Env).returns(RackResponse) }
        def call(env)
          method = env["REQUEST_METHOD"].to_s
          path = env["PATH_INFO"].to_s
          return control(method, path, env) if path.start_with?("/_fake/")
          return json(404, { "error" => "fake-finance: no route for #{method} #{path}" }) unless
            method == "POST" && path == "/statements"

          deliver(env)
        end

        private

        sig { params(env: Env).returns(RackResponse) }
        def deliver(env)
          key = env["HTTP_IDEMPOTENCY_KEY"].to_s
          return json(400, { "error" => "fake-finance: Idempotency-Key is required" }) if key.empty?

          statement = JSON.parse(T.unsafe(env["rack.input"]).read.to_s)
          @mutex.synchronize do
            status = book(key, env["HTTP_X_FLEET_STATEMENT_DIGEST"].to_s, statement)
            @deliveries << { "idempotency_key" => key, "status" => status }
            json(status, { "idempotency_key" => key })
          end
        rescue JSON::ParserError => e
          json(400, { "error" => "fake-finance: #{e.message}" })
        end

        # The status to answer; books the statement unless refused. Called under the mutex.
        sig { params(key: String, digest: String, statement: Record).returns(Integer) }
        def book(key, digest, statement)
          unless @status == 200
            @refused += 1
            return @status
          end

          duplicate = @booked.key?(key)
          @booked[key] ||= { "idempotency_key" => key, "digest" => digest, "statement" => statement }
          if @lose_replies.positive?
            @lose_replies -= 1
            return 504
          end
          duplicate ? 200 : 201
        end

        sig { params(method: String, path: String, env: Env).returns(RackResponse) }
        def control(method, path, env)
          case [method, path]
          when ["GET", "/_fake/statements"] then json(200, snapshot)
          when ["PUT", "/_fake/mode"] then mode(JSON.parse(T.unsafe(env["rack.input"]).read.to_s))
          when ["POST", "/_fake/reset"]
            @mutex.synchronize do
              @booked = {}
              @deliveries = []
              @refused = @lose_replies = 0
              @status = 200
            end
            json(200, { "reset" => true })
          else json(404, { "error" => "fake-finance: no route for #{method} #{path}" })
          end
        end

        sig { params(body: T::Hash[String, T.untyped]).returns(RackResponse) }
        def mode(body)
          @mutex.synchronize do
            @status = Integer(body["status"]) if body.key?("status")
            @lose_replies = Integer(body["lose_replies"]) if body.key?("lose_replies")
          end
          json(200, body)
        end

        sig { params(status: Integer, body: T.untyped).returns(RackResponse) }
        def json(status, body)
          [status, { "content-type" => "application/json" }, [JSON.generate(body)]]
        end
      end
    end
  end
end
