# typed: strict
# frozen_string_literal: true

require "fileutils"
require "minitar"
require "uri"
require "zlib"
require "sorbet-runtime"
require "fleet/aws_credentials/fetcher"
require "fleet/control/sandbox/backend"

module Fleet
  module Control
    module Sandbox
      # Runs the sandbox worker as a child process for `fleet run --local` and tests.
      # Layout under `root`: <root>/<run_id>/bundle (extracted bundle), <root>/<run_id>/ready
      # (written by the sandbox once it polls its task queue), <root>/<run_id>/sandbox.log,
      # and the records the reaper reads: `pid` (the sandbox, leader of its own process
      # group), `owner` (the pid of the process that spawned it) and `run_id`.
      #
      # The sandbox runs in its own process group so a Ctrl-C at the terminal does not reach
      # it, which also means nothing kills it when its spawner dies. So a start that fails
      # after spawning stops what it spawned, a retried start stops the previous attempt's
      # process first, `stop` also stops whatever the run directory records, and the reaper
      # (`Reaper`, through `recorded`) stops sandboxes whose run is closed, or unknown and
      # orphaned by its spawner.
      class LocalBackend < Backend
        extend T::Sig

        MODE = "local"

        # Every AWS identity variable unset (nil) in the child: it otherwise inherits control's
        # environment, and with it the platform's own AWS identity (design §10).
        UNSET_AWS_IDENTITY = T.let(AwsCredentials::IDENTITY_ENV.to_h { |name| [name, nil] }.freeze,
                                   T::Hash[String, T.nilable(String)])

        # A live sandbox process recorded under `root`. `orphaned` is true when the process
        # that spawned it is gone (its parent is no longer the recorded owner).
        class Recorded < T::Struct
          include Contracts::Serializable

          const :run_id, String
          const :pid, Integer
          const :orphaned, T::Boolean
        end

        # `ps` facts about one process.
        class ProcessInfo < T::Struct
          const :ppid, Integer
          const :command, String
        end

        sig { returns(String) }
        attr_reader :root

        sig do
          params(root: String, sandbox_bin: String, ready_timeout: Numeric, poll_interval: Numeric,
                 stop_grace: Numeric).void
        end
        def initialize(root:, sandbox_bin:, ready_timeout: 120, poll_interval: 0.5, stop_grace: 5)
          super()
          @root = root
          @sandbox_bin = sandbox_bin
          @ready_timeout = ready_timeout
          @poll_interval = poll_interval
          @stop_grace = stop_grace
        end

        sig { override.returns(String) }
        def mode
          MODE
        end

        sig { override.params(request: StartRequest, heartbeat: T.proc.void).returns(String) }
        def start(request, &heartbeat)
          run_id = request.input.run_id
          run_dir = run_dir_for(run_id)
          stop_recorded(run_dir) # a retried start: the previous attempt's process goes first
          FileUtils.rm_rf(run_dir)
          bundle_dir = File.join(run_dir, "bundle")
          extract_bundle(request.input.bundle_uri, bundle_dir)
          pid = spawn(request, run_dir, bundle_dir)
          ready = false
          begin
            wait_ready(pid, run_dir, &heartbeat)
            ready = true
          ensure
            terminate(pid) unless ready # failed, canceled or interrupted: nothing is left running
          end
          "#{MODE}:#{pid}"
        end

        # Stops the sandbox `sandbox_id` names and anything else the run directory records
        # (a process from an earlier start attempt), then removes the directory.
        sig { override.params(run_id: String, sandbox_id: String).void }
        def stop(run_id:, sandbox_id:)
          pid = parse_pid(sandbox_id)
          terminate(pid) if pid && alive?(pid)
          run_dir = run_dir_for(run_id)
          stop_recorded(run_dir)
          FileUtils.rm_rf(run_dir)
        end

        # Stops whatever sandbox the run directory records, for callers that hold no sandbox
        # id (`fleet run --local` on its way out). A no-op when nothing is recorded.
        sig { params(run_id: String).void }
        def stop_run(run_id)
          run_dir = run_dir_for(run_id)
          return unless File.directory?(run_dir)

          stop_recorded(run_dir)
          FileUtils.rm_rf(run_dir)
        end

        # Every live sandbox process recorded under `root`. A pid file whose process is gone,
        # or now belongs to something other than the sandbox binary (pid reuse), is skipped.
        sig { returns(T::Array[Recorded]) }
        def recorded
          Dir.glob(File.join(@root, "*", "pid")).filter_map do |pid_file|
            run_dir = File.dirname(pid_file)
            pid = recorded_pid(run_dir)
            next if pid.nil?

            info = sandbox_info(pid)
            next if info.nil?

            Recorded.new(run_id: recorded_run_id(run_dir), pid: pid, orphaned: orphaned?(run_dir, info))
          end
        end

        # `ps` facts for a live process, or nil when there is none.
        sig { params(pid: Integer).returns(T.nilable(ProcessInfo)) }
        def process_info(pid)
          out = IO.popen(["ps", "-o", "ppid=", "-o", "command=", "-p", pid.to_s], err: File::NULL, &:read).to_s
          ppid, command = out.strip.split(/\s+/, 2)
          return nil if ppid.nil?

          ProcessInfo.new(ppid: Integer(ppid), command: command.to_s)
        end

        sig { params(pid: Integer).returns(T::Boolean) }
        def alive?(pid)
          Process.kill(0, pid)
          true
        rescue Errno::ESRCH, Errno::EPERM
          false
        end

        sig { params(run_id: String).returns(String) }
        def run_dir_for(run_id)
          File.join(@root, run_id.gsub(/[^A-Za-z0-9_.-]/, "_"))
        end

        # Unpacks `file://` bundles: a `.tar.gz`/`.tgz`/`.tar` archive, or a plain directory
        # which is copied so the sandbox never writes into the author's checkout.
        sig { params(bundle_uri: String, dest: String).void }
        def extract_bundle(bundle_uri, dest)
          uri = URI.parse(bundle_uri)
          raise Error, "local backend only supports file:// bundles, got #{bundle_uri}" unless uri.scheme == "file"

          path = uri.path.to_s
          FileUtils.mkdir_p(dest)
          if File.directory?(path)
            FileUtils.cp_r(File.join(path, "."), dest)
          elsif path.end_with?(".tar.gz", ".tgz")
            Zlib::GzipReader.open(path) { |gz| Minitar.unpack(gz, dest, [], fsync: false) }
          elsif path.end_with?(".tar")
            File.open(path, "rb") { |io| Minitar.unpack(io, dest, [], fsync: false) }
          else
            raise Error, "unsupported bundle #{path}: expected a directory or .tar(.gz)"
          end
        end

        private

        # Spawns the sandbox in its own process group and records it in the run directory.
        sig { params(request: StartRequest, run_dir: String, bundle_dir: String).returns(Integer) }
        def spawn(request, run_dir, bundle_dir)
          env = UNSET_AWS_IDENTITY.merge(request.env, request.secret_env, "FLEET_BUNDLE_DIR" => bundle_dir,
                                                                          "FLEET_READY_FILE" => ready_file(run_dir))
          log = File.join(run_dir, "sandbox.log")
          File.write(File.join(run_dir, "run_id"), request.input.run_id)
          pid = Process.spawn(env, @sandbox_bin, pgroup: true, chdir: run_dir, out: log, err: log,
                                                 unsetenv_others: false)
          Process.detach(pid)
          File.write(File.join(run_dir, "owner"), Process.pid.to_s)
          File.write(File.join(run_dir, "pid"), pid.to_s)
          pid
        end

        # Stops the process the run directory's pid file names, if it is still a sandbox.
        sig { params(run_dir: String).void }
        def stop_recorded(run_dir)
          pid = recorded_pid(run_dir)
          terminate(pid) if pid && sandbox_info(pid)
        end

        # `process_info` for `pid` when it is alive and runs the sandbox binary.
        sig { params(pid: Integer).returns(T.nilable(ProcessInfo)) }
        def sandbox_info(pid)
          return nil unless alive?(pid)

          info = process_info(pid)
          return nil if info.nil?

          info.command.include?(@sandbox_bin) ? info : nil
        end

        sig { params(run_dir: String).returns(T.nilable(Integer)) }
        def recorded_pid(run_dir)
          read_int(File.join(run_dir, "pid"))
        end

        # True when the sandbox's spawner is gone: its parent is no longer the recorded owner
        # (or, for a directory written before the owner was recorded, it was reparented to init).
        sig { params(run_dir: String, info: ProcessInfo).returns(T::Boolean) }
        def orphaned?(run_dir, info)
          owner = read_int(File.join(run_dir, "owner"))
          owner.nil? ? info.ppid == 1 : info.ppid != owner
        end

        sig { params(run_dir: String).returns(String) }
        def recorded_run_id(run_dir)
          path = File.join(run_dir, "run_id")
          File.exist?(path) ? File.read(path).strip : File.basename(run_dir)
        end

        sig { params(path: String).returns(T.nilable(Integer)) }
        def read_int(path)
          Integer(File.read(path).strip, exception: false)
        rescue Errno::ENOENT
          nil
        end

        sig { params(run_dir: String).returns(String) }
        def ready_file(run_dir)
          File.join(run_dir, "ready")
        end

        # Waits for the sandbox to write its readiness file. The file is a courtesy: a
        # sandbox that is alive but silent past the timeout is treated as started and the
        # workflow's own activity timeouts take it from there.
        sig { params(pid: Integer, run_dir: String, heartbeat: T.proc.void).void }
        def wait_ready(pid, run_dir, &heartbeat)
          deadline = Time.now + @ready_timeout
          loop do
            unless alive?(pid)
              raise Error, "sandbox process #{pid} exited before becoming ready (see #{run_dir}/sandbox.log)"
            end
            return if File.exist?(ready_file(run_dir))
            return if Time.now >= deadline

            heartbeat.call
            pause(@poll_interval)
          end
        end

        sig { params(pid: Integer).void }
        def terminate(pid)
          signal(pid, "TERM")
          deadline = Time.now + @stop_grace
          pause(@poll_interval) while alive?(pid) && Time.now < deadline
          signal(pid, "KILL") if alive?(pid)
        end

        # Signals the whole process group so MCP servers and shells spawned by the sandbox
        # go with it.
        sig { params(pid: Integer, name: String).void }
        def signal(pid, name)
          Process.kill(name, -pid)
        rescue Errno::ESRCH, Errno::EPERM
          nil
        end

        sig { params(sandbox_id: String).returns(T.nilable(Integer)) }
        def parse_pid(sandbox_id)
          match = sandbox_id.match(/\A#{MODE}:(\d+)\z/)
          match && match[1].to_i
        end

        sig { params(seconds: Numeric).void }
        def pause(seconds)
          sleep(seconds)
        end
      end
    end
  end
end
