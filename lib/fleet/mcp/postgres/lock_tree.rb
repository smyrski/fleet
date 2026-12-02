# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/mcp/postgres/shape"

module Fleet
  module MCP
    module Postgres
      # The `locks` answer: who blocks whom, from each session's pg_blocking_pids. Each
      # blocking session that is not itself waiting is a root, with the sessions waiting on it
      # indented beneath; sessions only a lock cycle reaches follow, and a session already
      # shown is named, not repeated.
      module LockTree
        extend T::Sig

        # pid, blocked_by, user, state, xact_age, query_age, backend_start, query_start, query,
        # waiting_for (Monitor::LOCKS_SQL).
        Row = T.type_alias { T::Array[T.nilable(String)] }

        sig { params(rows: T::Hash[Integer, Row]).returns(String) }
        def self.render(rows)
          blockers = rows.transform_values { |row| Shape.int_array(row[1]) }.reject { |_, by| by.empty? }
          return "no session in this database is waiting on a lock held by another" if blockers.empty?

          children = waiters(blockers)
          roots = children.keys.reject { |pid| blockers.key?(pid) }
          lines = ["waiting sessions: #{blockers.size}; blocking at the root: #{roots.size}"]
          seen = T.let({}, T::Hash[Integer, TrueClass])
          # Roots first; then whatever only a cycle reaches (every member blocked by another).
          (roots.sort + children.keys.sort).each { |pid| branch(pid, rows, children, 0, lines, seen) unless seen[pid] }
          lines.join("\n")
        end

        # blocker pid => the pids waiting on it.
        sig { params(blockers: T::Hash[Integer, T::Array[Integer]]).returns(T::Hash[Integer, T::Array[Integer]]) }
        def self.waiters(blockers)
          children = T.let({}, T::Hash[Integer, T::Array[Integer]])
          blockers.each { |pid, by| by.each { |b| (children[b] ||= []) << pid } }
          children
        end

        sig do
          params(pid: Integer, rows: T::Hash[Integer, Row], children: T::Hash[Integer, T::Array[Integer]],
                 depth: Integer, lines: T::Array[String], seen: T::Hash[Integer, TrueClass]).void
        end
        def self.branch(pid, rows, children, depth, lines, seen) # rubocop:disable Metrics/ParameterLists
          indent = "  " * depth
          if seen[pid]
            lines << "#{indent}pid #{pid} (already shown above: a lock cycle)"
            return
          end

          seen[pid] = true
          lines << "#{indent}#{session_line(pid, rows[pid], depth.zero?)}"
          children.fetch(pid, []).uniq.sort.each { |child| branch(child, rows, children, depth + 1, lines, seen) }
        end

        sig { params(pid: Integer, row: T.nilable(Row), root: T::Boolean).returns(String) }
        def self.session_line(pid, row, root)
          return "pid #{pid} (not in this database)" if row.nil?

          _, _, user, state, xact_age, query_age, backend_start, query_start, query, waiting_for = row
          head = root ? "pid #{pid} blocks" : "pid #{pid} waits for #{waiting_for || 'a lock'}"
          "#{head}: user=#{user} state=#{state} xact_age=#{xact_age} query_age=#{query_age} " \
            "backend_start=#{backend_start} query_start=#{query_start} query: #{Shape.cell(query)}"
        end
        private_class_method :waiters, :branch, :session_line
      end
    end
  end
end
