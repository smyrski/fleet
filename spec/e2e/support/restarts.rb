# typed: false
# frozen_string_literal: true

module E2E
  # Waiting for the Rails server, and crash-and-restart of one stack process for specs that
  # check what survives a restart (spec/e2e/live_view_spec.rb). Included in Stack; uses its
  # `processes`, `gateway_url` and `@work_dir`.
  module Restarts
    # Kills the process (KILL, as a crash would) and starts it again, then waits until it is
    # serving: "brain" or "control" polling Temporal, "rails" answering /healthz.
    def restart_process(name)
      kill_process(name)
      start_process_again(name)
    end

    def kill_process(name)
      processes.kill(name)
      FileUtils.rm_f(File.join(@work_dir, "server.pid")) if name == "rails"
    end

    def start_process_again(name)
      processes.respawn(name)
      case name
      when "brain" then processes.wait_for_fresh_log("brain", /brain worker polling/, timeout_ms: Stack::BOOT_TIMEOUT_MS)
      when "control"
        processes.wait_for_fresh_log("control", /fleet-control polling/, timeout_ms: Stack::BOOT_TIMEOUT_MS)
      else wait_for_rails
      end
    end

    def wait_for_rails
      E2E.wait_until(timeout_ms: Stack::BOOT_TIMEOUT_MS, message: "the Rails server at #{gateway_url}/healthz") do
        processes.assert_alive!("rails")
        Net::HTTP.get_response(URI("#{gateway_url}/healthz")).is_a?(Net::HTTPSuccess)
      rescue SystemCallError
        false
      end
    end
  end
end
