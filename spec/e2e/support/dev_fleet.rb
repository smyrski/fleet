# typed: false
# frozen_string_literal: true

require "fileutils"
require "json"
require "net/http"
require "open3"
require "rbconfig"
require "securerandom"

module E2E
  # A local dev fleet started with the real `bin/dev up` (README "Run fleet locally") under
  # its own compose project and free ports, for spec/e2e/dev_fleet_spec.rb. Started on first
  # use; `stop!` (after the suite) interrupts it as Ctrl-C would and runs `bin/dev reset`.
  class DevFleet
    PORTS = %w[RAILS POSTGRES SOURCE_DB TEMPORAL TEMPORAL_UI SQS FAKE_LLM VAULT APPA APPA_RELAY].freeze
    TERMINAL = %w[succeeded failed canceled budget_exhausted].freeze
    BOOT_TIMEOUT_MS = 600_000

    def self.instance = (@instance ||= new)

    def self.stop!
      @instance&.stop!
    end

    attr_reader :env

    def initialize(root: ROOT)
      @root = root
      @project = "fleet-dev-e2e-#{SecureRandom.hex(3)}"
      @env = { "FLEET_DEV_PROJECT" => @project, "FLEET_DEV_LLM" => "fake" }
             .merge(PORTS.to_h { |name| ["FLEET_DEV_#{name}_PORT", E2E.free_port.to_s] })
      @log = File.join(root, "tmp", "e2e", "#{@project}.log")
    end

    def port(name) = Integer(@env.fetch("FLEET_DEV_#{name}_PORT"))
    def gateway_url = "http://127.0.0.1:#{port('RAILS')}"
    def temporal_ui_url = "http://127.0.0.1:#{port('TEMPORAL_UI')}"
    def database_url = "postgres://fleet:fleet@127.0.0.1:#{port('POSTGRES')}/fleet_dev"
    def work_dir = File.join(@root, "tmp", "dev", @project)
    def secrets = (@secrets ||= JSON.parse(File.read(File.join(work_dir, "secrets.json"))))

    def log_tail(lines: 80) = File.exist?(@log) ? File.readlines(@log).last(lines).join : "(no log yet)"

    # Runs `bin/dev up` in its own process group and waits for its banner.
    def start!
      return self if @pid

      FileUtils.mkdir_p(File.dirname(@log))
      @pid = Process.spawn(@env, RbConfig.ruby, "bin/dev", "up", chdir: @root, out: @log, err: %i[child out],
                                                                 pgroup: true)
      E2E.wait_until(timeout_ms: BOOT_TIMEOUT_MS, interval_ms: 1000, message: "bin/dev up to start") do
        raise Error, "bin/dev up exited:\n#{log_tail}" if Process.waitpid(@pid, Process::WNOHANG)

        File.read(@log).include?("fleet is up")
      end
      self
    end

    def stop!
      if @pid
        Process.kill("INT", -@pid)
        E2E.wait_until(timeout_ms: 60_000, message: "bin/dev up to stop") { Process.waitpid(@pid, Process::WNOHANG) }
        @pid = nil
      end
      out, status = bin_dev("reset")
      warn(out) unless status.success?
      FileUtils.rm_rf(work_dir)
    end

    # `bin/dev <args>` against this fleet: [output, status].
    def bin_dev(*) = Open3.capture2e(@env, RbConfig.ruby, "bin/dev", *, chdir: @root)

    # GET or POST (with a JSON body) on the gateway, or on `base`.
    def request(method, path, body: nil, headers: {}, base: gateway_url)
      uri = URI("#{base}#{path}")
      req = (method == :post ? Net::HTTP::Post : Net::HTTP::Get).new(uri, { "Content-Type" => "application/json" }
                                                                            .merge(headers))
      req.body = JSON.generate(body) if body
      Net::HTTP.start(uri.host, uri.port, read_timeout: 30) { |http| http.request(req) }
    end

    def bearer(source) = { "Authorization" => "Bearer #{secrets.fetch('webhooks').fetch(source)}" }

    def basic(password = secrets.fetch("ui_password"))
      { "Authorization" => "Basic #{["dev:#{password}"].pack('m0')}" }
    end

    def query(sql, params = [])
      require "pg"
      conn = PG.connect(database_url)
      conn.exec_params(sql, params).to_a
    ensure
      conn&.close
    end

    # Polls Postgres until the run is terminal; returns its row.
    def wait_for_run(run_id)
      E2E.wait_until(timeout_ms: 120_000, message: "run #{run_id} to finish") do
        row = query("SELECT run_id, team, name, status, turns, tool_calls FROM runs WHERE run_id = $1", [run_id]).first
        row if row && TERMINAL.include?(row["status"])
      end
    end
  end
end
