# typed: strict
# frozen_string_literal: true

require "json"
require "net/http"
require "optparse"
require "stringio"
require "uri"
require "sorbet-runtime"

module Fleet
  module CLI
    # `fleet agent <status|promote|rollback|pin> <team>/<name> [bundle-hash] [--gateway URL]
    #  [--token TOKEN] [--actor NAME] [--reason TEXT] [--json]`
    # Reads and changes which version of an agent is live through the gateway's rollout API
    # (design §6): the canary's state and both arms' measures, a manual promotion or
    # rollback, or a break-glass pin to a registered bundle hash. The gateway URL and the
    # `api` bearer token default to FLEET_GATEWAY_URL and FLEET_API_TOKEN; the actor to
    # USER. Exit 0 on success, 1 when the gateway refuses, 2 on usage errors.
    class Agent
      extend T::Sig

      USAGE = "usage: fleet agent <status|promote|rollback|pin> <team>/<name> [bundle-hash] [--gateway URL] " \
              "[--token TOKEN] [--actor NAME] [--reason TEXT] [--json]"
      ACTIONS = %w[status promote rollback pin].freeze

      Transport = T.type_alias do
        T.proc.params(method: String, uri: URI::Generic, token: String, body: T.nilable(String))
         .returns([Integer, String])
      end

      # The agent's rollout API root and the bearer token for it.
      class Target < T::Struct
        const :base, String
        const :token, String
      end

      class Options < T::Struct
        prop :gateway, T.nilable(String), default: nil
        prop :token, T.nilable(String), default: nil
        prop :actor, T.nilable(String), default: nil
        prop :reason, String, default: ""
        prop :json, T::Boolean, default: false
      end

      sig do
        params(out: T.any(IO, StringIO), env: T::Hash[String, T.nilable(String)], transport: T.nilable(Transport)).void
      end
      def initialize(out: $stdout, env: ENV.to_h, transport: nil)
        @out = out
        @env = env
        @transport = T.let(transport || HTTP, Transport)
      end

      HTTP = T.let(lambda do |method, uri, token, body|
        request = method == "GET" ? Net::HTTP::Get.new(uri) : Net::HTTP::Post.new(uri)
        request["Authorization"] = "Bearer #{token}"
        request["Content-Type"] = "application/json"
        request.body = body if body
        response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https") do |http|
          http.request(request)
        end
        [Integer(response.code), response.body.to_s]
      end, Transport)

      sig { params(argv: T::Array[String]).returns(Integer) }
      def run(argv)
        options = Options.new
        action, agent, hash = parse(argv, options)
        return usage unless ACTIONS.include?(action.to_s) && agent.to_s.match?(%r{\A[^/\s]+/[^/\s]+\z})
        return usage if action == "pin" && hash.nil?

        gateway = options.gateway || @env["FLEET_GATEWAY_URL"]
        token = options.token || @env["FLEET_API_TOKEN"]
        if gateway.nil? || token.nil?
          return usage("set --gateway (or FLEET_GATEWAY_URL) and --token (or FLEET_API_TOKEN)")
        end

        target = Target.new(base: "#{gateway.chomp('/')}/api/agents/#{agent}", token: token)
        status, body = call(T.must(action), target, hash, options)
        report(status, body, T.must(action), options)
      rescue OptionParser::ParseError => e
        usage(e.message)
      rescue SystemCallError, IOError, Net::OpenTimeout, Net::ReadTimeout => e
        warn "fleet agent: cannot reach the gateway: #{e.message}"
        1
      end

      private

      sig do
        params(action: String, target: Target, hash: T.nilable(String), options: Options).returns([Integer, String])
      end
      def call(action, target, hash, options)
        base = target.base
        token = target.token
        actor = options.actor || @env["USER"] || "cli"
        case action
        when "status" then @transport.call("GET", URI("#{base}/rollout"), token, nil)
        when "pin"
          @transport.call("POST", URI("#{base}/pin"), token, JSON.generate("bundle_hash" => hash, "actor" => actor))
        else
          @transport.call("POST", URI("#{base}/rollout/#{action}"), token,
                          JSON.generate("actor" => actor, "reason" => options.reason))
        end
      end

      sig { params(status: Integer, body: String, action: String, options: Options).returns(Integer) }
      def report(status, body, action, options)
        parsed = JSON.parse(body)
        unless status == 200
          warn "fleet agent #{action}: #{status} #{parsed.is_a?(Hash) ? parsed['error'] : body}"
          return 1
        end
        options.json ? @out.puts(JSON.pretty_generate(parsed)) : print_text(action, parsed)
        0
      rescue JSON::ParserError
        warn "fleet agent #{action}: #{status} #{body}"
        1
      end

      sig { params(action: String, body: T::Hash[String, T.untyped]).void }
      def print_text(action, body)
        case action
        when "status" then print_status(body)
        when "pin" then @out.puts "pinned #{body['agent']} to #{body['active_bundle_hash']}"
        else
          rollout = body.fetch("rollout")
          @out.puts "#{rollout['status']} rollout #{rollout['id']}: active version is now #{body['active_bundle_hash']}"
        end
      end

      sig { params(body: T::Hash[String, T.untyped]).void }
      def print_status(body)
        @out.puts "#{body['agent']}: active #{body['active_bundle_hash'] || 'none'}"
        status = body["rollout"]
        return @out.puts("no active canary") if status.nil?

        rollout = status.fetch("rollout")
        @out.puts "canary #{rollout['id']} since #{rollout['started_at']}: #{rollout.dig('spec', 'percent')}% to " \
                  "#{rollout['candidate_bundle_hash']}"
        %w[stable candidate].each do |arm|
          s = status.fetch(arm)
          @out.puts "  #{arm.ljust(9)} #{s['bundle_hash']}: #{s['succeeded']}/#{s['finished']} succeeded, " \
                    "#{s['failed']} failed, #{s['running']} running, #{s['spend_usd_micros']} micro-USD, " \
                    "#{s['denials']}/#{s['approvals']} approvals denied"
        end
        @out.puts "  next: #{status['decision']} (#{status['reason']})"
      end

      sig { params(message: T.nilable(String)).returns(Integer) }
      def usage(message = nil)
        warn "fleet agent: #{message}" if message
        warn USAGE
        2
      end

      sig { params(argv: T::Array[String], options: Options).returns(T::Array[T.nilable(String)]) }
      def parse(argv, options)
        args = argv.dup
        OptionParser.new do |o|
          o.banner = USAGE
          o.on("--gateway URL", "Gateway base URL (default FLEET_GATEWAY_URL)") { |v| options.gateway = v }
          o.on("--token TOKEN", "The gateway's api bearer token (default FLEET_API_TOKEN)") { |v| options.token = v }
          o.on("--actor NAME", "Who is making the change (default USER)") { |v| options.actor = v }
          o.on("--reason TEXT", "Why, recorded with a promotion or rollback") { |v| options.reason = v }
          o.on("--json", "Print the gateway's answer as JSON") { options.json = true }
        end.parse!(args)
        [args[0], args[1], args[2]]
      end
    end
  end
end
