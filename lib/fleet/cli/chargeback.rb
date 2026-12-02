# typed: strict
# frozen_string_literal: true

require "json"
require "optparse"
require "stringio"
require "uri"
require "sorbet-runtime"
require "fleet/money"
require "fleet/cli/agent"

module Fleet
  module CLI
    # `fleet chargeback <statement YYYY-MM | range FROM TO | close YYYY-MM | periods>
    #  [--team a,b] [--csv | --json] [--actor NAME] [--gateway URL] [--token TOKEN]`
    # Reads team chargeback statements and closes months through the gateway's chargeback
    # API (design §13 "Chargeback"). `statement` prints a month's statements (the closed
    # snapshot, or a preview while open), `range` live ledger sums between two dates (FROM
    # inclusive, TO exclusive), `close` closes a month (idempotent), `periods` the closed
    # months. `--csv` prints the API's CSV, `--json` its JSON; the default is a summary per
    # team. The gateway URL and `api` token default to FLEET_GATEWAY_URL and FLEET_API_TOKEN,
    # the actor to USER. Exit 0 on success, 1 when the gateway refuses, 2 on usage errors.
    class Chargeback
      extend T::Sig

      USAGE = "usage: fleet chargeback <statement YYYY-MM | range FROM TO | close YYYY-MM | periods> " \
              "[--team a,b] [--csv | --json] [--actor NAME] [--gateway URL] [--token TOKEN]"
      ARITY = T.let({ "statement" => 1, "range" => 2, "close" => 1, "periods" => 0 }.freeze, T::Hash[String, Integer])

      class Options < T::Struct
        prop :gateway, T.nilable(String), default: nil
        prop :token, T.nilable(String), default: nil
        prop :actor, T.nilable(String), default: nil
        prop :team, T.nilable(String), default: nil
        prop :format, String, default: "text"
      end

      sig do
        params(out: T.any(IO, StringIO), env: T::Hash[String, T.nilable(String)],
               transport: T.nilable(Agent::Transport)).void
      end
      def initialize(out: $stdout, env: ENV.to_h, transport: nil)
        @out = out
        @env = env
        @transport = T.let(transport || Agent::HTTP, Agent::Transport)
      end

      sig { params(argv: T::Array[String]).returns(Integer) }
      def run(argv)
        options = Options.new
        action, *args = parse(argv, options)
        return usage unless ARITY[action.to_s] == args.size

        gateway = options.gateway || @env["FLEET_GATEWAY_URL"]
        token = options.token || @env["FLEET_API_TOKEN"]
        if gateway.nil? || token.nil?
          return usage("set --gateway (or FLEET_GATEWAY_URL) and --token (or FLEET_API_TOKEN)")
        end

        status, body = call(T.must(action), args, "#{gateway.chomp('/')}/api/chargeback", token, options)
        report(status, body, T.must(action), options)
      rescue OptionParser::ParseError => e
        usage(e.message)
      rescue SystemCallError, IOError, Net::OpenTimeout, Net::ReadTimeout => e
        warn "fleet chargeback: cannot reach the gateway: #{e.message}"
        1
      end

      private

      sig do
        params(action: String, args: T::Array[String], base: String, token: String, options: Options)
          .returns([Integer, String])
      end
      def call(action, args, base, token, options)
        case action
        when "periods" then @transport.call("GET", URI("#{base}/periods"), token, nil)
        when "close"
          actor = options.actor || @env["USER"] || "cli"
          @transport.call("POST", URI("#{base}/periods/#{args.first}/close"), token, JSON.generate("actor" => actor))
        else
          query = action == "range" ? { "from" => args[0], "to" => args[1] } : { "period" => args[0] }
          query["team"] = options.team if options.team
          query["format"] = "csv" if options.format == "csv"
          @transport.call("GET", URI("#{base}/statements?#{URI.encode_www_form(query)}"), token, nil)
        end
      end

      sig { params(status: Integer, body: String, action: String, options: Options).returns(Integer) }
      def report(status, body, action, options)
        return refused(status, body, action) unless [200, 201].include?(status)
        return @out.print(body).then { 0 } if options.format == "csv"

        parsed = JSON.parse(body)
        options.format == "json" ? @out.puts(JSON.pretty_generate(parsed)) : print_text(action, parsed, status)
        0
      end

      sig { params(status: Integer, body: String, action: String).returns(Integer) }
      def refused(status, body, action)
        parsed = JSON.parse(body)
        warn "fleet chargeback #{action}: #{status} #{parsed.is_a?(Hash) ? parsed['error'] : body}"
        1
      rescue JSON::ParserError
        warn "fleet chargeback #{action}: #{status} #{body}"
        1
      end

      sig { params(action: String, body: T::Hash[String, T.untyped], status: Integer).void }
      def print_text(action, body, status)
        return print_periods(body.fetch("periods")) if action == "periods"

        span = body["period"] || "#{body['from']} to #{body['to']}"
        verb = { "close" => status == 201 ? "closed " : "already closed " }.fetch(action, "")
        @out.puts "#{verb}#{span} (#{body['status']}): #{usd(body['total_usd_micros'])} charged, " \
                  "#{usd(body['adjustments_usd_micros'])} adjustments, #{usd(body['unmapped_usd_micros'])} unmapped, " \
                  "#{body['reconciled'] ? 'reconciles with' : 'DOES NOT reconcile with'} the ledger " \
                  "(#{body['ledger_usd_micros']} micro-USD)"
        body.fetch("statements").each do |statement|
          @out.puts "  #{statement['team'].ljust(24)} #{usd(statement['total_usd_micros']).rjust(16)}  " \
                    "#{statement['calls']} rows, #{usd(statement['unmapped_usd_micros'])} unmapped"
        end
      end

      sig { params(periods: T::Array[T::Hash[String, T.untyped]]).void }
      def print_periods(periods)
        return @out.puts("no month has been closed") if periods.empty?

        periods.each do |p|
          @out.puts "#{p['period']}  closed #{p['closed_at']} by #{p['closed_by']}: #{p['statements']} teams, " \
                    "#{usd(p['total_usd_micros'])}"
        end
      end

      sig { params(micros: Integer).returns(String) }
      def usd(micros) = Money.format_usd(micros, places: 6)

      sig { params(message: T.nilable(String)).returns(Integer) }
      def usage(message = nil)
        warn "fleet chargeback: #{message}" if message
        warn USAGE
        2
      end

      sig { params(argv: T::Array[String], options: Options).returns(T::Array[String]) }
      def parse(argv, options)
        args = argv.dup
        OptionParser.new do |o|
          o.banner = USAGE
          o.on("--team TEAMS", "Only these teams (comma-separated)") { |v| options.team = v }
          o.on("--csv", "Print the statements as CSV") { options.format = "csv" }
          o.on("--json", "Print the gateway's answer as JSON") { options.format = "json" }
          o.on("--actor NAME", "Who closes the month (default USER)") { |v| options.actor = v }
          o.on("--gateway URL", "Gateway base URL (default FLEET_GATEWAY_URL)") { |v| options.gateway = v }
          o.on("--token TOKEN", "The gateway's api bearer token (default FLEET_API_TOKEN)") { |v| options.token = v }
        end.parse!(args)
        args
      end
    end
  end
end
