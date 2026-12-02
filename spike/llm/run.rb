# typed: false
# frozen_string_literal: true

# Phase 0 coverage spike for RubyLLM and ruby_llm-mcp. Each provider check runs only when
# its credentials are present in the environment (see .env.example); MCP checks always run.
# Results go into ADR-0007.

require "bundler/setup"
require "dotenv/load"
require "ruby_llm"
require "ruby_llm/mcp"
require "socket"

module SpikeLLM
  class WeatherTool < RubyLLM::Tool
    description "Get the current weather for a city (fake data for the spike)"
    param :city, desc: "City name"

    def execute(city:)
      { city: city, temp_c: 21, sky: "clear" }
    end
  end

  PROVIDERS = [
    { name: "Anthropic", env: %w[ANTHROPIC_API_KEY], model: ENV.fetch("ANTHROPIC_MODEL", "claude-sonnet-5-5"),
      provider: :anthropic },
    { name: "OpenAI", env: %w[OPENAI_API_KEY], model: ENV.fetch("OPENAI_MODEL", "gpt-5"), provider: :openai },
    { name: "Bedrock", env: %w[AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_REGION],
      model: ENV.fetch("BEDROCK_MODEL", "anthropic.claude-sonnet-4-5"), provider: :bedrock },
    { name: "OpenAI-compatible (Triton/vLLM)", env: %w[OPENAI_COMPAT_BASE_URL OPENAI_COMPAT_MODEL],
      model: ENV.fetch("OPENAI_COMPAT_MODEL", nil), provider: :openai, compat: true }
  ].freeze

  class Runner
    def initialize
      @results = []
      RubyLLM.configure do |c|
        c.anthropic_api_key = ENV.fetch("ANTHROPIC_API_KEY", nil)
        c.openai_api_key = ENV.fetch("OPENAI_API_KEY", nil)
        c.bedrock_api_key = ENV.fetch("AWS_ACCESS_KEY_ID", nil)
        c.bedrock_secret_key = ENV.fetch("AWS_SECRET_ACCESS_KEY", nil)
        c.bedrock_region = ENV.fetch("AWS_REGION", nil)
        c.log_level = Logger::WARN
      end
    end

    def run
      check("model registry refresh (live provider lists)") { refresh_registry }
      PROVIDERS.each do |p|
        missing = p[:env].reject { |k| ENV.fetch(k, nil) && !ENV[k].empty? }
        if missing.any?
          @results << [p[:name], :skipped, "set #{missing.join(', ')} to run"]
          next
        end
        check(p[:name]) { provider_check(p) }
      end
      check("MCP stdio (ruby_llm-mcp -> mcp gem)") { mcp_stdio }
      check("MCP streamable HTTP (ruby_llm-mcp -> mcp gem)") { mcp_http }
      check("model registry pricing + capabilities") { registry }
      report
    end

    # ---- checks -----------------------------------------------------------------------

    def provider_check(spec)
      ctx = spec[:compat] ? compat_context : RubyLLM
      chat = ctx.chat(model: spec[:model], provider: spec[:provider],
                      assume_model_exists: spec[:compat] == true)
      calls = []
      chat.with_tool(WeatherTool)
      # on_tool_call is deprecated in RubyLLM 1.16
      hook = chat.respond_to?(:before_tool_call) ? :before_tool_call : :on_tool_call
      chat.public_send(hook) { |tc| calls << tc.name }
      chunks = 0
      question = "What is the weather in Paris right now? Use the weather tool, then answer in one line."
      msg = chat.ask(question) do |_chunk|
        chunks += 1
      end
      raise "tool not called" if calls.empty?
      raise "no token usage reported" unless msg.input_tokens && msg.output_tokens

      format("tool=%s stream_chunks=%d tokens in=%d out=%d cached=%s",
             calls.first, chunks, msg.input_tokens, msg.output_tokens, msg.cached_tokens.inspect)
    end

    # The bundled registry lags new models; the router refreshes it from provider APIs at boot.
    def refresh_registry
      before = RubyLLM.models.all.size
      RubyLLM.models.refresh!
      after = RubyLLM.models.all.size
      "#{before} bundled -> #{after} live models; claude-sonnet-5-5 known: #{RubyLLM.models.all.any? do |m|
        m.id == 'claude-sonnet-5-5'
      end}"
    end

    def compat_context
      RubyLLM.context do |c|
        c.openai_api_base = ENV.fetch("OPENAI_COMPAT_BASE_URL")
        c.openai_api_key = ENV.fetch("OPENAI_COMPAT_API_KEY", "none")
      end
    end

    def mcp_stdio
      client = RubyLLM::MCP.client(
        name: "spike-stdio", transport_type: :stdio,
        config: { command: "bundle", args: ["exec", "ruby", File.join(__dir__, "mcp_stdio_server.rb")],
                  env: { "BUNDLE_GEMFILE" => File.expand_path("../../Gemfile", __dir__) } }
      )
      exercise(client)
    ensure
      client&.stop
    end

    def mcp_http
      port = free_port
      pid = Process.spawn("bundle", "exec", "ruby", File.join(__dir__, "mcp_http_server.rb"), port.to_s,
                          out: File::NULL, err: File::NULL)
      wait_for_port(port)
      client = RubyLLM::MCP.client(name: "spike-http", transport_type: :streamable,
                                   config: { url: "http://127.0.0.1:#{port}/" })
      exercise(client)
    ensure
      client&.stop
      if pid
        Process.kill("TERM", pid)
        Process.wait(pid)
      end
    end

    def exercise(client)
      names = client.tools.map(&:name).sort
      raise "tools listed: #{names.inspect}" unless names == %w[add echo]

      sum = client.tool("add").execute(a: 2, b: 3)
      text = sum.respond_to?(:text) ? sum.text : sum.to_s
      raise "add returned #{sum.inspect}" unless text.to_s.include?("5")

      converts = client.tools.first.is_a?(RubyLLM::Tool)
      "listed #{names.join(',')}; add(2,3) -> #{text}; tools convert to RubyLLM tools: #{converts}"
    end

    def registry
      info = RubyLLM.models.find("claude-sonnet-4-5")
      raise "registry entry missing pricing" unless info.input_price_per_million&.positive?

      format("%s: ctx=%s tools=%s in=$%.2f/M out=$%.2f/M", info.id, info.context_window,
             info.supports_functions?, info.input_price_per_million, info.output_price_per_million)
    end

    # ---- plumbing ---------------------------------------------------------------------

    def check(name)
      note = yield
      @results << [name, :pass, note]
    rescue StandardError => e
      @results << [name, :fail, "#{e.class}: #{e.message.lines.first&.strip}"]
    end

    def free_port
      s = TCPServer.new("127.0.0.1", 0)
      s.addr[1]
    ensure
      s&.close
    end

    def wait_for_port(port, timeout: 15)
      deadline = Time.zone.now + timeout
      begin
        TCPSocket.new("127.0.0.1", port).close
      rescue Errno::ECONNREFUSED
        raise "server did not start" if Time.zone.now > deadline

        sleep 0.2
        retry
      end
    end

    def report
      puts "\nRubyLLM #{RubyLLM::VERSION} / ruby_llm-mcp #{RubyLLM::MCP::VERSION} coverage\n\n"
      @results.each { |name, status, note| puts format("  %-44s %-8s %s", name, status.to_s.upcase, note) }
      failed = @results.count { |_, s, _| s == :fail }
      puts "\n#{failed} failed, #{@results.count { |_, s, _| s == :skipped }} skipped"
      failed.zero? ? 0 : 1
    end
  end
end

exit SpikeLLM::Runner.new.run if $PROGRAM_NAME == __FILE__
