# typed: strict
# frozen_string_literal: true

require "json"
require "net/http"
require "uri"
require "sorbet-runtime"

module Fleet
  module Control
    module Slack
      # Minimal Slack Web API client over Net::HTTP (no gem, design §14). Every call is a
      # form-encoded POST with the bot token as a bearer; structured parameters (Block Kit
      # `blocks`) travel as JSON strings, which every method accepts. The token never
      # appears in errors, logs, or `inspect`.
      class Client
        extend T::Sig

        BASE_URL = "https://slack.com/api"
        Params = T.type_alias { T::Hash[String, T.untyped] }

        class Error < StandardError; end

        # Slack gives interactive handlers 3 seconds; a call that cannot finish well inside that
        # fails fast. Net::HTTP takes the timeout as a Rational, so no float is involved.
        sig { params(token: String, base_url: String, timeout_ms: Integer).void }
        def initialize(token:, base_url: BASE_URL, timeout_ms: 2500)
          @token = token
          @base_url = base_url
          @timeout = T.let(Rational(timeout_ms, 1000), Rational)
        end

        sig { returns(String) }
        def inspect
          "#<#{self.class.name} base_url=#{@base_url} token=[REDACTED]>"
        end
        alias to_s inspect

        # Posts a message; returns the channel id and the message ts, which together name the
        # message for later `update_message` calls. `channel` may be an id or a `#name`.
        sig do
          params(channel: String, text: String, thread_ts: T.nilable(String), blocks: T.nilable(T::Array[Params]))
            .returns(Params)
        end
        def post_message(channel:, text:, thread_ts: nil, blocks: nil)
          params = { "channel" => channel, "text" => text }
          params["thread_ts"] = thread_ts if thread_ts
          params["blocks"] = blocks if blocks
          result = call("chat.postMessage", params)
          { "channel" => result.fetch("channel"), "ts" => result.fetch("ts") }
        end

        sig { params(channel: String, message_ts: String, text: String, blocks: T.nilable(T::Array[Params])).returns(Params) }
        def update_message(channel:, message_ts:, text:, blocks: nil)
          params = { "channel" => channel, "ts" => message_ts, "text" => text }
          params["blocks"] = blocks || []
          result = call("chat.update", params)
          { "channel" => result.fetch("channel"), "ts" => result.fetch("ts") }
        end

        # A message only `user` sees, in the thread when `thread_ts` is given.
        sig { params(channel: String, user: String, text: String, thread_ts: T.nilable(String)).void }
        def post_ephemeral(channel:, user:, text:, thread_ts: nil)
          params = { "channel" => channel, "user" => user, "text" => text }
          params["thread_ts"] = thread_ts if thread_ts
          call("chat.postEphemeral", params)
        end

        # Opens a modal for the user whose interaction carried `trigger_id` (valid for 3
        # seconds after the click). Returns the view id.
        sig { params(trigger_id: String, view: Params).returns(String) }
        def open_view(trigger_id:, view:)
          call("views.open", { "trigger_id" => trigger_id, "view" => view }).dig("view", "id").to_s
        end

        # Every user group with its members: `[{"id", "handle", "users" => [ids]}]`.
        sig { returns(T::Array[Params]) }
        def usergroups
          result = call("usergroups.list", { "include_users" => "true", "include_disabled" => "false" })
          Array(result["usergroups"]).map do |group|
            { "id" => group["id"].to_s, "handle" => group["handle"].to_s, "users" => Array(group["users"]).map(&:to_s) }
          end
        end

        # The `#name` of a channel id (nil when the channel is unknown to the app).
        sig { params(channel_id: String).returns(T.nilable(String)) }
        def channel_name(channel_id)
          name = call("conversations.info", { "channel" => channel_id }).dig("channel", "name")
          name.is_a?(String) ? "##{name}" : nil
        rescue Error
          nil
        end

        # One Web API call. Raises `Error` with Slack's error code when `ok` is false.
        sig { params(method: String, params: Params).returns(Params) }
        def call(method, params)
          uri = URI.parse("#{@base_url}/#{method}")
          request = Net::HTTP::Post.new(uri)
          request["Authorization"] = "Bearer #{@token}"
          request["Content-Type"] = "application/x-www-form-urlencoded"
          request.body = URI.encode_www_form(encode(params))
          options = { use_ssl: uri.scheme == "https", open_timeout: @timeout, read_timeout: @timeout }
          response = Net::HTTP.start(uri.host.to_s, uri.port, **options) { |http| http.request(request) }
          parse(method, response)
        end

        private

        sig { params(params: Params).returns(T::Array[[String, String]]) }
        def encode(params)
          params.map { |key, value| [key, value.is_a?(Hash) || value.is_a?(Array) ? JSON.generate(value) : value.to_s] }
        end

        sig { params(method: String, response: Net::HTTPResponse).returns(Params) }
        def parse(method, response)
          raise Error, "#{method}: HTTP #{response.code}" unless response.code.start_with?("2")

          body = JSON.parse(response.body.to_s)
          return body if body.is_a?(Hash) && body["ok"] == true

          raise Error, "#{method}: #{(body.is_a?(Hash) && body['error']) || 'not ok'}"
        rescue JSON::ParserError
          raise Error, "#{method}: invalid JSON response"
        end
      end
    end
  end
end
