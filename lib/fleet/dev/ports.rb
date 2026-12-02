# typed: strict
# frozen_string_literal: true

require "socket"
require "sorbet-runtime"

module Fleet
  module Dev
    # Checks that the host ports `bin/dev up` publishes are free before it starts anything,
    # so a port another project holds stops it with the variable to change instead of a
    # half-started stack. Ports this project's own running services hold are skipped.
    module Ports
      extend T::Sig

      Probe = T.type_alias { T.proc.params(port: Integer).returns(T::Boolean) }

      # Something accepts connections on 127.0.0.1:port.
      LISTENING = T.let(lambda do |port|
        Socket.tcp("127.0.0.1", port, connect_timeout: 1).close
        true
      rescue SystemCallError, SocketError
        false
      end, Probe)

      # Raises one Error naming every busy port, its variable and (when a container
      # publishes it) the container. `owners` maps a host port to a container name.
      sig do
        params(wanted: T::Hash[String, Integer], variables: T::Hash[String, String], owners: T::Hash[Integer, String],
               probe: Probe).void
      end
      def self.check!(wanted, variables:, owners: {}, probe: LISTENING)
        busy = wanted.select { |_, port| probe.call(port) }
        return if busy.empty?

        lines = busy.map do |name, port|
          holder = owners[port] ? "container #{owners[port]}" : "another process"
          "  #{name}: 127.0.0.1:#{port} is in use by #{holder}; set #{variables.fetch(name)} to a free port"
        end
        raise Error, "ports in use, nothing was started:\n#{lines.join("\n")}"
      end

      # Host port => container name, from `podman ps --format '{{.Names}}\t{{.Ports}}'`
      # lines such as "coi-postgres-1\t0.0.0.0:5432->5432/tcp, 127.0.0.1:8025->8025/tcp" and
      # ranges such as "127.0.0.1:6333-6334->6333-6334/tcp".
      sig { params(output: String).returns(T::Hash[Integer, String]) }
      def self.owners(output)
        output.lines.each_with_object({}) do |line, owners|
          name, ports = line.chomp.split("\t", 2)
          ports.to_s.scan(/:(\d+)(?:-(\d+))?->/) do |first, last|
            (Integer(first)..Integer(last || first)).each { |port| owners[port] = name.to_s }
          end
        end
      end
    end
  end
end
