# typed: strict
# frozen_string_literal: true

require "json"
require "uri"
require "sorbet-runtime"

module Fleet
  module Testing
    # A Rack stand-in for the Slack Web API in end-to-end tests (docs/e2e.md). Point
    # SLACK_API_URL at `<server>/api` and every Fleet process talks to it instead of Slack.
    #
    # Web API methods (form-encoded POSTs, the way Control::Slack::Client sends them):
    #   chat.postMessage  chat.update  chat.postEphemeral  views.open  usergroups.list
    #   conversations.info  auth.test
    # A `#name` channel resolves to a stable id (`C` + the upcased name), and every posted
    # message gets the next `ts`. `views.open` needs a `trigger_id` and a modal `view` and
    # answers with the next view id (`V` + a sequence number). Unknown methods and calls without a bearer token answer
    # `ok: false` like Slack does.
    #
    # Control endpoints, used by specs:
    #   GET  /_fake/calls        every Web API call received, oldest first
    #   POST /_fake/reset        forget calls and messages
    #   PUT  /_fake/usergroups   replace the user groups (JSON list of {id, handle, users})
    #   GET  /_fake/health
    module FakeSlack
      class App
        extend T::Sig

        Env = T.type_alias { T::Hash[String, T.untyped] }
        RackResponse = T.type_alias { [Integer, T::Hash[String, String], T::Array[String]] }
        Call = T.type_alias { T::Hash[String, T.untyped] }
        Group = T.type_alias { T::Hash[String, T.untyped] }

        # First message ts; later ones count up by one microsecond-style suffix.
        BASE_TS = 1_767_225_600
        JSON_PARAMS = %w[blocks attachments view].freeze

        sig { params(usergroups: T::Array[Group]).void }
        def initialize(usergroups: [])
          @mutex = T.let(Mutex.new, Mutex)
          @usergroups = usergroups
          @calls = T.let([], T::Array[Call])
          @channels = T.let({}, T::Hash[String, String]) # id => name
          @seq = T.let(0, Integer)
          @views = T.let(0, Integer)
        end

        # A copy of every Web API call: {"seq", "method", "params", "authorized", "response"}.
        sig { returns(T::Array[Call]) }
        def calls
          @mutex.synchronize { JSON.parse(JSON.generate(@calls)) }
        end

        sig { void }
        def reset
          @mutex.synchronize do
            @calls = []
            @channels = {}
            @seq = 0
            @views = 0
          end
        end

        sig { params(env: Env).returns(RackResponse) }
        def call(env)
          method = env["REQUEST_METHOD"].to_s
          path = env["PATH_INFO"].to_s
          return control(method, path, env) if path.start_with?("/_fake/")
          unless method == "POST" && path.start_with?("/api/")
            return json(404,
                        { "ok" => false,
                          "error" => "unknown_route" })
          end

          api(path.delete_prefix("/api/"), env)
        end

        private

        sig { params(method: String, path: String, env: Env).returns(RackResponse) }
        def control(method, path, env)
          case [method, path]
          when ["GET", "/_fake/calls"] then json(200, { "calls" => calls })
          when ["POST", "/_fake/reset"]
            reset
            json(200, { "reset" => true })
          when ["PUT", "/_fake/usergroups"] then replace_usergroups(env)
          when ["GET", "/_fake/health"] then json(200, { "ok" => true, "calls" => @mutex.synchronize { @calls.size } })
          else json(404, { "error" => "fake-slack: no route for #{method} #{path}" })
          end
        end

        sig { params(env: Env).returns(RackResponse) }
        def replace_usergroups(env)
          groups = JSON.parse(read_body(env))
          return json(422, { "error" => "usergroups must be a list" }) unless groups.is_a?(Array)

          @mutex.synchronize { @usergroups = groups }
          json(200, { "usergroups" => groups.size })
        rescue JSON::ParserError => e
          json(422, { "error" => e.message })
        end

        sig { params(name: String, env: Env).returns(RackResponse) }
        def api(name, env)
          params = parse_params(read_body(env))
          authorized = env["HTTP_AUTHORIZATION"].to_s.match?(/\ABearer \S+\z/)
          @mutex.synchronize do
            response = authorized ? answer(name, params) : { "ok" => false, "error" => "not_authed" }
            @calls << { "seq" => @calls.size + 1, "method" => name, "params" => params, "authorized" => authorized,
                        "response" => response }
            json(200, response)
          end
        end

        # Runs under the mutex.
        sig { params(name: String, params: T::Hash[String, T.untyped]).returns(T::Hash[String, T.untyped]) }
        def answer(name, params)
          case name
          when "chat.postMessage"
            channel = channel_id(params["channel"].to_s)
            ts = next_ts
            { "ok" => true, "channel" => channel, "ts" => ts,
              "message" => { "text" => params["text"], "ts" => ts, "thread_ts" => params["thread_ts"] }.compact }
          when "chat.update" then { "ok" => true, "channel" => params["channel"], "ts" => params["ts"] }
          when "chat.postEphemeral" then { "ok" => true, "message_ts" => next_ts }
          when "views.open" then open_view(params)
          when "usergroups.list" then { "ok" => true, "usergroups" => @usergroups }
          when "conversations.info" then conversation(params["channel"].to_s)
          when "auth.test" then { "ok" => true, "user_id" => "U_FLEETBOT" }
          else { "ok" => false, "error" => "unknown_method" }
          end
        end

        # Slack refuses a view without a trigger id or one that is not a modal.
        sig { params(params: T::Hash[String, T.untyped]).returns(T::Hash[String, T.untyped]) }
        def open_view(params)
          return { "ok" => false, "error" => "invalid_trigger_id" } if params["trigger_id"].to_s.empty?

          view = params["view"]
          return { "ok" => false, "error" => "invalid_arguments" } unless view.is_a?(Hash) && view["type"] == "modal"

          @views += 1
          { "ok" => true, "view" => view.merge("id" => "V#{@views}") }
        end

        sig { params(channel: String).returns(T::Hash[String, T.untyped]) }
        def conversation(channel)
          name = @channels[channel]
          return { "ok" => false, "error" => "channel_not_found" } if name.nil?

          { "ok" => true, "channel" => { "id" => channel, "name" => name } }
        end

        # `#ops` -> `COPS`; an id passes through.
        sig { params(channel: String).returns(String) }
        def channel_id(channel)
          return channel unless channel.start_with?("#")

          name = channel.delete_prefix("#")
          id = "C#{name.upcase.gsub(/[^A-Z0-9]/, '')}"
          @channels[id] = name
          id
        end

        sig { returns(String) }
        def next_ts
          @seq += 1
          format("%<seconds>d.%<micros>06d", seconds: BASE_TS, micros: @seq)
        end

        sig { params(body: String).returns(T::Hash[String, T.untyped]) }
        def parse_params(body)
          URI.decode_www_form(body).to_h.to_h do |key, value|
            [key, JSON_PARAMS.include?(key) ? parse_json(value) : value]
          end
        end

        sig { params(value: String).returns(T.untyped) }
        def parse_json(value)
          JSON.parse(value)
        rescue JSON::ParserError
          value
        end

        sig { params(env: Env).returns(String) }
        def read_body(env)
          input = env["rack.input"]
          input ? input.read.to_s : ""
        end

        sig { params(status: Integer, body: T::Hash[String, T.untyped]).returns(RackResponse) }
        def json(status, body)
          [status, { "content-type" => "application/json" }, [JSON.generate(body)]]
        end
      end
    end
  end
end
