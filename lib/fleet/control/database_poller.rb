# typed: strict
# frozen_string_literal: true

require "digest"
require "json"
require "time"
require "temporalio/activity"
require "temporalio/workflow"
require "sorbet-runtime"
require "fleet/contracts"
require "fleet/registry"
require "fleet/schema/database_trigger"
require "fleet/control/vault"
require "fleet/control/database_driver"
require "fleet/control/gateway_client"

module Fleet
  module Control
    # One tick of a database trigger (design §7.4). The tick reads the trigger's cursor from
    # the registry, leases a database user from Vault, runs the query with the cursor bound,
    # hands the rows to the gateway as events, and advances the cursor with compare-and-set.
    #
    # Events go out before the cursor moves, so a tick that dies in between re-emits on the
    # next one; event ids and dedupe keys are derived from the rows, so the gateway's
    # event-id receipt absorbs the repeat, whether or not the first run is still open (it
    # answers 200, which counts as accepted here). The cursor only moves past rows the
    # gateway accepted: on backpressure (max_parallel, rate limit) it stops at the last
    # accepted cursor value that the rejected row does not share, and the next tick resumes.
    class DatabasePoller
      extend T::Sig

      KEY_PREFIX = "fleet-dbpoll:"
      ROW_LIMIT = 500
      STATEMENT_TIMEOUT_MS = 30_000

      class Error < StandardError; end

      # A database trigger of an active agent version, addressed by its position in
      # `spec.triggers`. `key` is both the Temporal Schedule id and the cursor key.
      class Target < T::Struct
        const :agent, Contracts::AgentRef
        const :index, Integer
        const :trigger, Schema::DatabaseTrigger

        extend T::Sig

        sig { returns(String) }
        def key
          DatabasePoller.key(agent, index)
        end
      end

      class Result < T::Struct
        include Contracts::Serializable

        const :key, String
        const :rows, Integer, default: 0
        const :emitted, Integer, default: 0
        const :deferred, T::Boolean, default: false   # backpressure stopped the tick early
        const :suppressed, T::Boolean, default: false # condition mode inside its cooldown
        const :cursor, T.nilable(String), default: nil
        const :skipped, T.nilable(String), default: nil
      end

      Clock = T.type_alias { T.proc.returns(Time) }

      sig { params(agent: Contracts::AgentRef, index: Integer).returns(String) }
      def self.key(agent, index)
        "#{KEY_PREFIX}#{agent}:#{index}"
      end

      # Every database trigger across the active agent versions. A trigger the poller cannot
      # parse is left out (and so has no schedule); the validator should have refused it.
      sig { params(store: Registry::Store).returns(T::Array[Target]) }
      def self.targets(store)
        store.active_agent_versions.flat_map do |version|
          agent = Contracts::AgentRef.new(team: version.team, name: version.name)
          version.triggers.each_with_index.filter_map do |config, index|
            trigger = parse(config)
            trigger && Target.new(agent: agent, index: index, trigger: trigger)
          end
        end
      end

      sig { params(config: T::Hash[String, T.untyped]).returns(T.nilable(Schema::DatabaseTrigger)) }
      def self.parse(config)
        return nil unless config["type"] == "database"

        Schema::DatabaseTrigger.parse(config)
      rescue KeyError, ArgumentError, TypeError
        nil
      end

      sig do
        params(store: Registry::Store, vault: T.nilable(Vault), gateway: T.nilable(GatewayClient),
               drivers: T::Hash[String, DatabaseDriver], clock: Clock).void
      end
      def initialize(store:, vault:, gateway:, drivers: { "postgres" => DatabaseDriver::Postgres.new },
                     clock: -> { Time.now.utc })
        @store = store
        @vault = vault
        @gateway = gateway
        @drivers = drivers
        @clock = clock
      end

      sig { params(agent: Contracts::AgentRef, index: Integer).returns(Result) }
      def tick(agent, index)
        key = self.class.key(agent, index)
        version = @store.find_agent_version(agent)
        return Result.new(key: key, skipped: "no active version for #{agent}") if version.nil?

        config = version.triggers[index]
        trigger = config && self.class.parse(config)
        return Result.new(key: key, skipped: "trigger #{index} of #{agent} is not a database trigger") if trigger.nil?

        now = @clock.call
        cursor = load_cursor(key, trigger, now)
        rows = query(trigger, version.plan, cursor.value)
        emit(Target.new(agent: agent, index: index, trigger: trigger), cursor, rows, now)
      end

      private

      sig { params(key: String, trigger: Schema::DatabaseTrigger, now: Time).returns(Registry::CursorRecord) }
      def load_cursor(key, trigger, now)
        existing = @store.get_cursor(key)
        return existing unless existing.nil?

        initial = trigger.cursor_initial == Schema::DatabaseTrigger::INITIAL_NOW ? now.iso8601 : trigger.cursor_initial
        @store.put_cursor(Registry::CursorRecord.new(key: key, value: initial, updated_at: now.iso8601),
                          expected_version: nil)
        # Re-read: either ours at version 0 or the one a concurrent tick created first.
        T.must(@store.get_cursor(key))
      end

      sig do
        params(trigger: Schema::DatabaseTrigger, plan: Contracts::RunPlan, cursor: T.nilable(String))
          .returns(T::Array[DatabaseDriver::Row])
      end
      def query(trigger, plan, cursor)
        vault = @vault
        raise Error, "database triggers need Vault (VAULT_ADDR, VAULT_TOKEN)" if vault.nil?

        role = credential_role(trigger, plan)
        driver = @drivers.fetch(trigger.driver) { raise Error, "no #{trigger.driver} driver" }
        lease = vault.lease_database(role: role)
        begin
          driver.rows(DatabaseDriver::Query.new(target: trigger.target, username: lease.username,
                                                password: lease.password, sql: trigger.query, cursor: cursor,
                                                column: trigger.cursor_column, limit: ROW_LIMIT,
                                                timeout_ms: STATEMENT_TIMEOUT_MS))
        ensure
          lease_id = lease.lease_id
          vault.revoke_lease(lease_id: lease_id) unless lease_id.nil?
        end
      end

      sig { params(trigger: Schema::DatabaseTrigger, plan: Contracts::RunPlan).returns(String) }
      def credential_role(trigger, plan)
        spec = plan.credentials.find { |c| c.name == trigger.credential && c.engine == "database" }
        role = spec&.role
        raise Error, "credential #{trigger.credential} is not a database credential with a role" if role.nil?

        role
      end

      sig do
        params(target: Target, cursor: Registry::CursorRecord, rows: T::Array[DatabaseDriver::Row], now: Time)
          .returns(Result)
      end
      def emit(target, cursor, rows, now)
        return Result.new(key: target.key, cursor: cursor.value) if rows.empty?

        column = target.trigger.cursor_column
        raise Error, "the query does not return the cursor column #{column}" unless rows.fetch(0).key?(column)

        case target.trigger.mode
        when "batch" then emit_once(target, cursor, rows, now, "batch")
        when "condition" then emit_condition(target, cursor, rows, now)
        else emit_rows(target, cursor, rows, now)
        end
      end

      # per_row: one event per row, in cursor order, stopping at the first backpressure.
      sig do
        params(target: Target, cursor: Registry::CursorRecord, rows: T::Array[DatabaseDriver::Row], now: Time)
          .returns(Result)
      end
      def emit_rows(target, cursor, rows, now)
        column = target.trigger.cursor_column
        accepted = T.let([], T::Array[DatabaseDriver::Row])
        rejected = T.let(nil, T.nilable(DatabaseDriver::Row))
        rows.each do |row|
          dedupe = "db:#{target.index}:#{row_key(target.trigger, row)}"
          if deliver(target, dedupe, { "row" => row }).accepted?
            accepted << row
          else
            rejected = row
            break
          end
        end
        # Rows sharing the rejected row's cursor value are re-read next tick (`> :cursor`
        # would otherwise skip the rejected one); the accepted ones dedupe at the gateway.
        safe = rejected.nil? ? accepted : accepted.reject { |r| r[column] == rejected[column] }
        advance(target, cursor, last_value(safe, column), cursor.last_fired_at, now,
                rows: rows.size, emitted: accepted.size, deferred: !rejected.nil?)
      end

      # condition: one event when rows exist, then quiet for `cooldown`. Rows seen inside the
      # cooldown are consumed without an event; that is what the cooldown suppresses.
      sig do
        params(target: Target, cursor: Registry::CursorRecord, rows: T::Array[DatabaseDriver::Row], now: Time)
          .returns(Result)
      end
      def emit_condition(target, cursor, rows, now)
        fired = cursor.last_fired_at
        if fired && epoch_ms(now) - epoch_ms(Time.iso8601(fired)) < target.trigger.cooldown_seconds * 1000
          return advance(target, cursor, last_value(rows, target.trigger.cursor_column), fired, now,
                         rows: rows.size, emitted: 0, suppressed: true)
        end

        emit_once(target, cursor, rows, now, "condition")
      end

      # batch (and a firing condition): one event carrying every row of the tick.
      sig do
        params(target: Target, cursor: Registry::CursorRecord, rows: T::Array[DatabaseDriver::Row], now: Time,
               kind: String).returns(Result)
      end
      def emit_once(target, cursor, rows, now, kind)
        last = last_value(rows, target.trigger.cursor_column)
        unless deliver(target, "db:#{target.index}:#{kind}:#{last}", { "rows" => rows }).accepted?
          return Result.new(key: target.key, rows: rows.size, deferred: true, cursor: cursor.value)
        end

        fired = kind == "condition" ? now.iso8601 : cursor.last_fired_at
        advance(target, cursor, last, fired, now, rows: rows.size, emitted: 1)
      end

      # Stores the new position (compare-and-set on the version read at the start of the
      # tick) unless nothing moved. A lost race means another tick already advanced it.
      sig do
        params(target: Target, cursor: Registry::CursorRecord, value: T.nilable(String), fired: T.nilable(String),
               now: Time, rows: Integer, emitted: Integer, deferred: T::Boolean, suppressed: T::Boolean)
          .returns(Result)
      end
      def advance(target, cursor, value, fired, now, rows:, emitted:, deferred: false, suppressed: false) # rubocop:disable Metrics/ParameterLists
        value ||= cursor.value
        unless value == cursor.value && fired == cursor.last_fired_at
          record = Registry::CursorRecord.new(key: target.key, value: value, last_fired_at: fired,
                                              updated_at: now.iso8601)
          unless @store.put_cursor(record, expected_version: cursor.version)
            raise Error, "cursor #{target.key} moved during the tick (version #{cursor.version})"
          end
        end
        Result.new(key: target.key, rows: rows, emitted: emitted, deferred: deferred, suppressed: suppressed,
                   cursor: value)
      end

      sig do
        params(target: Target, dedupe_key: String, payload: T::Hash[String, T.untyped])
          .returns(GatewayClient::Delivery)
      end
      def deliver(target, dedupe_key, payload)
        gateway = @gateway
        raise Error, "database triggers need FLEET_GATEWAY_URL and FLEET_DATABASE_TRIGGER_SECRET" if gateway.nil?

        id = "evt_db_#{Digest::SHA256.hexdigest("#{target.key}\n#{dedupe_key}")[0, 32]}"
        gateway.deliver(target.agent, {
                          "id" => id, "dedupe_key" => dedupe_key, "poller" => target.key,
                          "trigger_index" => target.index,
                          "payload" => payload.merge("poller" => target.key, "mode" => target.trigger.mode),
                          "labels" => { "poller" => target.key, "mode" => target.trigger.mode }
                        })
      end

      # The trigger's `dedupe_key` template with `{{ row.<column> }}` filled in, or a hash of
      # the whole row when the trigger has none.
      sig { params(trigger: Schema::DatabaseTrigger, row: DatabaseDriver::Row).returns(String) }
      def row_key(trigger, row)
        template = trigger.dedupe_key
        return "sha256:#{Digest::SHA256.hexdigest(JSON.generate(row.sort.to_h))}" if template.nil?

        template.gsub(/\{\{\s*row\.([A-Za-z0-9_]+)\s*\}\}/) do
          column = T.must(Regexp.last_match(1))
          raise Error, "dedupe_key references row.#{column}, which the query does not return" unless row.key?(column)

          row[column].to_s
        end
      end

      sig { params(rows: T::Array[DatabaseDriver::Row], column: String).returns(T.nilable(String)) }
      def last_value(rows, column)
        rows.filter_map { |r| r[column] }.last
      end

      sig { params(time: Time).returns(Integer) }
      def epoch_ms(time)
        (time.to_i * 1000) + (Integer(time.usec) / 1000)
      end
    end

    # `dbpoll.tick`: one tick of the poller for `{"team", "name", "index"}`.
    class DatabasePollTickActivity < Temporalio::Activity::Definition
      extend T::Sig

      activity_name "dbpoll.tick"

      sig { params(poller: DatabasePoller).void }
      def initialize(poller:)
        super()
        @poller = poller
      end

      sig { params(raw: T::Hash[String, T.untyped]).returns(T::Hash[String, T.untyped]) }
      def execute(raw)
        agent = Contracts::AgentRef.new(team: raw.fetch("team"), name: raw.fetch("name"))
        @poller.tick(agent, Integer(raw.fetch("index"))).to_h
      end
    end

    # Started by each trigger's Temporal Schedule (overlap SKIP, so one tick at a time per
    # trigger). A failed tick is not retried in place: the next scheduled tick is the retry.
    class DatabasePollWorkflow < Temporalio::Workflow::Definition
      extend T::Sig

      workflow_name "DatabasePollWorkflow"

      TASK_QUEUE = "control"
      TICK_TIMEOUT_SECONDS = 300

      sig { params(input: T::Hash[String, T.untyped]).returns(T.untyped) }
      def execute(input)
        Temporalio::Workflow.execute_activity(
          "dbpoll.tick", input, task_queue: TASK_QUEUE, start_to_close_timeout: TICK_TIMEOUT_SECONDS,
                                retry_policy: Temporalio::RetryPolicy.new(max_attempts: 1)
        )
      end
    end
  end
end
