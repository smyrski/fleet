# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "tempfile"

module Fleet
  module Sandbox
    # Runs one command in a fresh process group with a curated environment, a timeout, an
    # optional heartbeat callback, and cooperative cancellation. The whole process group is
    # killed on timeout or cancel so pipelines and script children do not outlive the call.
    # Used by the shell tool, the scripts server, and SDK introspection.
    module Subprocess
      extend T::Sig

      POLL_INTERVAL = 0.05
      HEARTBEAT_INTERVAL = 2.0

      class Options < T::Struct
        const :env, T::Hash[String, String], default: {}
        const :stdin, String, default: ""
        const :timeout, Float, default: 60.0
        const :chdir, T.nilable(String), default: nil
        const :heartbeat, T.nilable(T.proc.void), default: nil
        const :canceled, T.nilable(T.proc.returns(T::Boolean)), default: nil
      end

      class Result < T::Struct
        const :stdout, String
        const :stderr, String
        const :exit_code, T.nilable(Integer)
        const :timed_out, T::Boolean, default: false
        const :canceled, T::Boolean, default: false
        const :duration_ms, Integer, default: 0

        extend T::Sig

        sig { returns(T::Boolean) }
        def success?
          exit_code&.zero? == true && !timed_out && !canceled
        end
      end

      sig { params(argv: T::Array[String], options: Options).returns(Result) }
      def self.run(argv, options = Options.new)
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        out = Tempfile.new("fleet-out")
        err = Tempfile.new("fleet-err")
        pid = spawn(argv, options, T.must(out.path), T.must(err.path))
        status = wait(pid, started + options.timeout, options.heartbeat, options.canceled)
        duration = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round
        Result.new(stdout: File.read(T.must(out.path)), stderr: File.read(T.must(err.path)),
                   exit_code: status[:exit_code], timed_out: status[:timed_out], canceled: status[:canceled],
                   duration_ms: duration)
      ensure
        out&.close!
        err&.close!
      end

      sig { params(argv: T::Array[String], options: Options, out: String, err: String).returns(Integer) }
      def self.spawn(argv, options, out, err)
        reader, writer = IO.pipe
        spawn_options = { pgroup: true, unsetenv_others: true, in: reader, out: out, err: err }
        spawn_options[:chdir] = options.chdir unless options.chdir.nil?
        pid = T.unsafe(Process).spawn(options.env, *argv, **spawn_options)
        reader.close
        feed(writer, options.stdin)
        pid
      end

      sig { params(pipe: IO, data: String).void }
      def self.feed(pipe, data)
        Thread.new do
          pipe.write(data)
        rescue IOError, Errno::EPIPE
          nil
        ensure
          pipe.close
        end
      end

      sig do
        params(pid: Integer, deadline: Float, heartbeat: T.nilable(T.proc.void),
               canceled: T.nilable(T.proc.returns(T::Boolean))).returns(T::Hash[Symbol, T.untyped])
      end
      def self.wait(pid, deadline, heartbeat, canceled)
        next_beat = Process.clock_gettime(Process::CLOCK_MONOTONIC) + HEARTBEAT_INTERVAL
        loop do
          _, status = Process.wait2(pid, Process::WNOHANG)
          return { exit_code: status.exitstatus, timed_out: false, canceled: false } unless status.nil?

          now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          return kill_group(pid, canceled: false) if now >= deadline
          return kill_group(pid, canceled: true) if canceled&.call

          if heartbeat && now >= next_beat
            heartbeat.call
            next_beat = now + HEARTBEAT_INTERVAL
          end
          sleep POLL_INTERVAL
        end
      end

      # TERM the whole group, give it a moment, then KILL whatever is left. macOS reports
      # EPERM for a group whose leader is already a zombie, so that is treated like ESRCH.
      sig { params(pid: Integer, canceled: T::Boolean).returns(T::Hash[Symbol, T.untyped]) }
      def self.kill_group(pid, canceled:)
        signal_group(pid, "TERM")
        reaped = 5.times.any? do
          sleep 0.1
          !Process.wait2(pid, Process::WNOHANG).nil?
        end
        unless reaped
          signal_group(pid, "KILL")
          Process.wait(pid)
        end
        { exit_code: nil, timed_out: !canceled, canceled: canceled }
      rescue Errno::ECHILD
        { exit_code: nil, timed_out: !canceled, canceled: canceled }
      end

      sig { params(pid: Integer, signal: String).void }
      def self.signal_group(pid, signal)
        Process.kill("-#{signal}", pid)
      rescue Errno::ESRCH, Errno::EPERM
        begin
          Process.kill(signal, pid)
        rescue Errno::ESRCH, Errno::EPERM
          nil
        end
      end
    end
  end
end
