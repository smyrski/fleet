# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/registry"
require "fleet/control/slack/client"

module Fleet
  module Gateway
    module Slack
      # Maps `@fleet <trigger-word> <text>` to an agent (design §14): the active version whose
      # `slack` trigger declares that `mention`, restricted to the trigger's `channels` when
      # it lists any. Channel ids match directly; `#name` entries are matched against the
      # channel's name from `conversations.info` (cached per process; names are static data).
      class Router
        extend T::Sig

        class Match < T::Struct
          const :version, Registry::AgentVersionRecord
          const :trigger, T::Hash[String, T.untyped]
          const :text, String
        end

        # A mention that routes nowhere; the message is safe to show the user.
        class Rejection < StandardError; end

        # Leading user mentions, including the `<@U123|name>` form.
        MENTION = /\A\s*(<@[^>\s]+>\s*)+/

        sig { params(store: Registry::Store, client: Control::Slack::Client).void }
        def initialize(store:, client:)
          @store = store
          @client = client
          @mutex = T.let(Mutex.new, Mutex)
          @names = T.let({}, T::Hash[String, T.nilable(String)])
        end

        # Splits a mention into [trigger word, text]; nil when there is no trigger word.
        sig { params(text: String).returns(T.nilable([String, String])) }
        def self.parse(text)
          word, rest = text.sub(MENTION, "").strip.split(/\s+/, 2)
          word.nil? || word.empty? ? nil : [word.downcase, rest.to_s]
        end

        sig { params(text: String, channel_id: String).returns(Match) }
        def mention(text, channel_id)
          parsed = self.class.parse(text)
          raise Rejection, "Tell me what to do: `@fleet <trigger-word> <text>`." if parsed.nil?

          word, rest = parsed
          candidates = candidates(word)
          raise Rejection, "Unknown trigger word `#{word}`. Available: #{available}." if candidates.empty?

          version, trigger = candidates.find { |_v, t| channel_allowed?(t["channels"], channel_id) }
          raise Rejection, "`#{word}` is not enabled in this channel." if version.nil? || trigger.nil?

          Match.new(version: version, trigger: trigger, text: rest)
        end

        private

        sig { params(word: String).returns(T::Array[[Registry::AgentVersionRecord, T::Hash[String, T.untyped]]]) }
        def candidates(word)
          @store.active_agent_versions.flat_map do |version|
            slack_triggers(version).select { |t| t["mention"].to_s.downcase == word }.map { |t| [version, t] }
          end
        end

        sig { params(version: Registry::AgentVersionRecord).returns(T::Array[T::Hash[String, T.untyped]]) }
        def slack_triggers(version)
          version.triggers.select { |t| t["type"] == "slack" }
        end

        sig { returns(String) }
        def available
          words = @store.active_agent_versions.flat_map { |v| slack_triggers(v).map { |t| t["mention"].to_s } }
          words = words.reject(&:empty?).uniq.sort
          words.empty? ? "none" : words.map { |w| "`#{w}`" }.join(", ")
        end

        sig { params(channels: T.untyped, channel_id: String).returns(T::Boolean) }
        def channel_allowed?(channels, channel_id)
          list = channels.is_a?(Array) ? channels.map(&:to_s) : []
          return true if list.empty? || list.include?(channel_id)

          name = channel_name(channel_id)
          !name.nil? && list.include?(name)
        end

        sig { params(channel_id: String).returns(T.nilable(String)) }
        def channel_name(channel_id)
          @mutex.synchronize do
            @names.fetch(channel_id) { @names[channel_id] = @client.channel_name(channel_id) }
          end
        end
      end
    end
  end
end
