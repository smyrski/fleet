# typed: strict
# frozen_string_literal: true

require "fileutils"
require "sorbet-runtime"
require "stringio"
require "fleet/dev/config"
require "fleet/dev/health"

module Fleet
  module Dev
    # Runs the local fleet's host processes (Rails, brain, control) the way foreman would:
    # each in its own process group, every output line echoed with a coloured `name |`
    # prefix and appended to <log_dir>/<name>.log. `stop_all` sends TERM to every group at
    # once and KILL to whatever is still running after the grace period.
    class Supervisor
      extend T::Sig

      COLORS = [36, 35, 33, 32, 34, 31].freeze

      WIDTH = 8

      Clock = T.type_alias { T.proc.returns(Integer) }

      # One supervised process.
      class Child < T::Struct
        const :name, String
        const :pid, Integer
        const :reader, Thread
        prop :status, T.nilable(Process::Status), default: nil
      end

      sig do
        params(root: String, log_dir: String, out: T.any(IO, StringIO), color: T::Boolean, clock: Clock).void
      end
      def initialize(root:, log_dir:, out: $stdout, color: false, clock: Health::MONOTONIC)
        @root = root
        @log_dir = log_dir
        @out = out
        @color = color
        @clock = clock
        @children = T.let({}, T::Hash[String, Child])
        @labels = T.let({}, T::Hash[String, String])
        @lock = T.let(Mutex.new, Mutex)
      end

      sig { params(name: String).returns(String) }
      def log_path(name) = File.join(@log_dir, "#{name}.log")

      sig { params(name: String, argv: T::Array[String], env: T::Hash[String, T.nilable(String)]).returns(Integer) }
      def start(name, argv, env)
        FileUtils.mkdir_p(@log_dir)
        File.write(log_path(name), "")
        @labels[name] = label(name, @labels.size)
        reader, writer = IO.pipe
        pid = T.unsafe(Process).spawn(env, *argv, chdir: @root, out: writer, err: writer, in: File::NULL, pgroup: true)
        writer.close
        @children[name] = Child.new(name: name, pid: pid, reader: Thread.new { pump(name, reader) })
        pid
      end

      sig { returns(T::Array[String]) }
      def names = @children.keys

      # The first child that has exited (reaping it), or nil while all run.
      sig { returns(T.nilable(String)) }
      def exited
        @children.each_value do |child|
          return child.name if child.status

          _, status = Process.waitpid2(child.pid, Process::WNOHANG)
          if status
            child.status = status
            return child.name
          end
        end
        nil
      end

      sig { params(name: String).returns(T.nilable(Process::Status)) }
      def status(name) = @children.fetch(name).status

      # TERM to every process group, then reap each one, with KILL after `grace_ms`.
      sig { params(grace_ms: Integer).void }
      def stop_all(grace_ms: 15_000)
        running = @children.values.reject(&:status)
        running.each { |child| signal(child.pid, "TERM") }
        deadline = @clock.call + grace_ms
        running.each { |child| reap(child, deadline) }
        @children.each_value { |child| child.reader.join(2) }
      end

      # Kills local sandboxes left by runs that never finished: LocalBackend writes each
      # one's process group to <sandbox root>/<run id>/pid.
      sig { params(sandbox_root: String).returns(Integer) }
      def self.kill_sandboxes(sandbox_root)
        Dir.glob(File.join(sandbox_root, "*", "pid")).count do |pidfile|
          Process.kill("KILL", -Integer(File.read(pidfile).strip))
          true
        rescue Errno::ESRCH, Errno::EPERM, ArgumentError
          false
        end
      end

      private

      sig { params(name: String, reader: IO).void }
      def pump(name, reader)
        File.open(log_path(name), "a") do |log|
          log.sync = true
          reader.each_line do |line|
            log.write(line)
            @lock.synchronize { @out.write("#{@labels.fetch(name)}#{line.end_with?("\n") ? line : "#{line}\n"}") }
          end
        end
      ensure
        reader.close
      end

      sig { params(name: String, index: Integer).returns(String) }
      def label(name, index)
        text = "#{name.ljust(WIDTH)} | "
        @color ? "\e[#{COLORS.fetch(index % COLORS.size)}m#{text}\e[0m" : text
      end

      sig { params(pid: Integer, sig: String).void }
      def signal(pid, sig)
        Process.kill(sig, -pid)
      rescue Errno::ESRCH, Errno::EPERM
        nil
      end

      sig { params(child: Child, deadline: Integer).void }
      def reap(child, deadline)
        loop do
          _, status = Process.waitpid2(child.pid, Process::WNOHANG)
          return child.status = status if status

          if @clock.call >= deadline
            signal(child.pid, "KILL")
            child.status = T.must(Process.waitpid2(child.pid)).last
            return
          end
          sleep(0.05)
        end
      rescue Errno::ECHILD
        nil
      end
    end
  end
end
