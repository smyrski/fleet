# typed: false
# frozen_string_literal: true

require "English"
require "open3"

module E2E
  # The real Fleet processes of one e2e stack, each in its own process group with its output
  # in <log_dir>/<name>.log. Used by Stack; specs reach logs through `stack.log_tail`.
  class Processes
    STOP_TIMEOUT_MS = 15_000

    def initialize(env:, root:, log_dir:)
      @env = env
      @root = root
      @log_dir = log_dir
      @pids = {}
      @commands = {}
    end

    def log_path(name) = File.join(@log_dir, "#{name}.log")

    def spawn(name, *cmd)
      File.write(log_path(name), "")
      @commands[name] = cmd
      @pids[name] = Process.spawn(@env, *cmd, chdir: @root, out: log_path(name), err: %i[child out], pgroup: true)
    end

    # Kills a process group outright (a crash, not a shutdown) and waits for it to be gone.
    def kill(name)
      signal(name, "KILL")
      Process.waitpid(@pids.fetch(name))
    rescue Errno::ECHILD
      nil
    end

    # Starts a killed process again with the command it was spawned with; its log continues
    # in the same file after a marker line, so a spec can wait for a fresh startup line.
    def respawn(name)
      File.write(log_path(name), "\n==== respawned ====\n", mode: "a")
      @pids[name] = Process.spawn(@env, *@commands.fetch(name), chdir: @root, out: [log_path(name), "a"],
                                                                err: %i[child out], pgroup: true)
    end

    # Like wait_for_log, but only counting output after the last respawn marker.
    def wait_for_fresh_log(name, pattern, timeout_ms:)
      E2E.wait_until(timeout_ms: timeout_ms, message: "#{name} to restart (#{pattern.source})") do
        assert_alive!(name)
        File.read(log_path(name)).split("==== respawned ====").last.to_s.match?(pattern)
      end
    end

    # Runs a command to completion (migrations); raises with its output on failure.
    def run!(name, *cmd)
      out, status = Open3.capture2e(@env, *cmd, chdir: @root)
      File.write(log_path(name), out)
      raise Error, "#{name} failed (#{cmd.join(' ')}):\n#{out}" unless status.success?
    end

    def wait_for_log(name, pattern, timeout_ms:)
      E2E.wait_until(timeout_ms: timeout_ms, message: "#{name} to start (#{pattern.source})") do
        assert_alive!(name)
        File.read(log_path(name)).match?(pattern)
      end
    end

    def assert_alive!(name)
      pid = @pids.fetch(name)
      return unless Process.waitpid(pid, Process::WNOHANG)

      @pids.delete(name)
      raise Error, "#{name} exited during startup (#{$CHILD_STATUS}); log:\n" \
                   "#{File.read(log_path(name)).lines.last(40).join}"
    end

    # TERM to every process group first so they shut down in parallel, then reap each one,
    # escalating to KILL after STOP_TIMEOUT_MS.
    def stop_all
      @pids.each_key { |name| signal(name, "TERM") }
      @pids.each_key { |name| reap(name) } # rubocop:disable Style/CombinableLoops
      @pids.clear
    end

    # Sandboxes run in their own process groups (LocalBackend writes <run dir>/pid), so
    # stopping the control worker does not stop a sandbox whose run never finished.
    def self.kill_sandboxes(sandbox_root)
      Dir.glob(File.join(sandbox_root, "*", "pid")).each do |pidfile|
        Process.kill("KILL", -Integer(File.read(pidfile).strip))
      rescue Errno::ESRCH, Errno::EPERM, ArgumentError
        nil
      end
    end

    private

    def signal(name, sig)
      Process.kill(sig, -@pids.fetch(name))
    rescue Errno::ESRCH, Errno::EPERM
      nil
    end

    def reap(name)
      pid = @pids.fetch(name)
      E2E.wait_until(timeout_ms: STOP_TIMEOUT_MS, interval_ms: 100, message: "#{name} to stop") do
        Process.waitpid(pid, Process::WNOHANG)
      end
    rescue Errno::ECHILD
      nil
    rescue Error
      signal(name, "KILL")
      Process.waitpid(pid)
    end
  end
end
