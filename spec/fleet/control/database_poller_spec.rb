# typed: false
# frozen_string_literal: true

require "fleet/control/database_poller"
require "support/factories"

# Returns queued result sets in order and records each query it was asked to run.
class FakeDatabaseDriver < Fleet::Control::DatabaseDriver
  attr_reader :queries
  attr_accessor :before_rows

  def initialize(*results)
    super()
    @results = results
    @queries = []
  end

  def rows(query)
    @queries << query
    before_rows&.call
    @results.shift || []
  end
end

RSpec.describe Fleet::Control::DatabasePoller do
  let(:store) { Fleet::Registry::MemoryStore.new }
  let(:agent) { Fleet::Contracts::AgentRef.new(team: "payments", name: "retry-review") }
  let(:key) { "fleet-dbpoll:payments/retry-review:1" }
  let(:vault) { typed_double(Fleet::Control::Vault, revoke_lease: true) }
  let(:gateway) { typed_double(Fleet::Control::GatewayClient) }
  let(:now) { [Time.utc(2026, 11, 1, 12, 0, 0)] }
  let(:sent) { [] }
  let(:statuses) { [] } # gateway answers in order; 202 once they run out
  let(:trigger) do
    { "type" => "database", "credential" => "db-ro", "target" => "postgres://replica/payments",
      "query" => "SELECT id, failed_at FROM r WHERE failed_at > :cursor", "cursor" => { "column" => "failed_at" },
      "interval" => "1m", "mode" => "per_row", "dedupe_key" => "{{ row.id }}" }
  end
  let(:credentials) { [Fleet::Contracts::CredentialSpec.new(name: "db-ro", engine: "database", role: "payments-ro")] }

  define_method(:register) do |**overrides|
    store.register_agent_version(Fleet::Registry::AgentVersionRecord.new(
                                   team: agent.team, name: agent.name, bundle_hash: "sha256:v1", bundle_uri: "b.tar",
                                   plan: Factories.run_plan(credentials: credentials),
                                   triggers: [{ "type" => "api" }, trigger.merge(overrides)],
                                   created_at: "2026-11-01T00:00:00Z"
                                 ))
  end

  define_method(:poller) do |driver, vault: self.vault, gateway: self.gateway|
    described_class.new(store: store, vault: vault, gateway: gateway, drivers: { "postgres" => driver },
                        clock: -> { now.first })
  end

  define_method(:row) { |id, at| { "id" => id.to_s, "failed_at" => at } }

  before do
    allow(vault).to receive(:lease_database).with(role: "payments-ro").and_return(
      Fleet::Control::Vault::DatabaseLease.new(username: "v-ro", password: "pw", lease_id: "database/creds/l1")
    )
    allow(gateway).to receive(:deliver) do |to, event|
      sent << [to.to_s, event]
      Fleet::Control::GatewayClient::Delivery.new(status: statuses.shift || 202)
    end
  end

  describe ".targets" do
    it "lists parseable database triggers of active versions under their schedule keys" do
      register
      store.register_agent_version(Fleet::Registry::AgentVersionRecord.new(
                                     team: "ops", name: "x", bundle_hash: "sha256:x", bundle_uri: "x.tar",
                                     plan: Factories.run_plan, triggers: [trigger.except("query"), trigger],
                                     created_at: "2026-11-01T00:00:00Z"
                                   ))
      expect(described_class.targets(store).map(&:key)).to eq([key, "fleet-dbpoll:ops/x:1"])
    end
  end

  describe "#tick" do
    it "skips an agent without a version and a trigger that is not a database trigger" do
      driver = FakeDatabaseDriver.new
      expect(poller(driver).tick(agent, 1).skipped).to eq("no active version for payments/retry-review")
      register
      expect(poller(driver).tick(agent,
                                 0).skipped).to eq("trigger 0 of payments/retry-review is not a database trigger")
      expect(poller(driver).tick(agent, 7).skipped).to include("trigger 7")
      expect(driver.queries).to eq([])
    end

    it "starts the cursor at now, emits one event per row, advances, and revokes the lease" do
      register
      driver = FakeDatabaseDriver.new([row(1, "2026-11-01 12:00:01+00"), row(2, "2026-11-01 12:00:02+00")])
      result = poller(driver).tick(agent, 1)
      expect(result.to_h).to eq("key" => key, "rows" => 2, "emitted" => 2, "deferred" => false,
                                "suppressed" => false, "cursor" => "2026-11-01 12:00:02+00")
      query = driver.queries.first
      expect([query.cursor, query.username, query.password, query.column, query.limit, query.timeout_ms])
        .to eq(["2026-11-01T12:00:00Z", "v-ro", "pw", "failed_at", 500, 30_000])
      expect(sent.map { |to, e| [to, e["dedupe_key"], e["payload"]["row"]["id"], e["poller"]] })
        .to eq([["payments/retry-review", "db:1:1", "1", key], ["payments/retry-review", "db:1:2", "2", key]])
      expect(sent.first.last["id"]).to match(/\Aevt_db_[0-9a-f]{32}\z/)
      expect(sent.first.last["labels"]).to eq("poller" => key, "mode" => "per_row")
      expect(sent.first.last["trigger_index"]).to eq(1)
      expect(store.get_cursor(key).to_h).to include("value" => "2026-11-01 12:00:02+00", "version" => 1)
      expect(vault).to have_received(:revoke_lease).with(lease_id: "database/creds/l1")
    end

    it "stops at backpressure and keeps rows that share the rejected row's cursor value" do
      register("cursor" => { "column" => "failed_at", "initial" => "0" })
      statuses.push(202, 202, 503)
      rows = [row(1, "10"), row(2, "20"), row(3, "20"), row(4, "30")]
      result = poller(FakeDatabaseDriver.new(rows)).tick(agent, 1)
      expect([result.emitted, result.deferred, result.cursor]).to eq([2, true, "10"])
      expect(sent.size).to eq(3)
    end

    it "leaves the cursor alone when the first row is refused or nothing comes back" do
      register("cursor" => { "column" => "failed_at", "initial" => "5" })
      statuses.push(429)
      driver = FakeDatabaseDriver.new([row(1, "10")], [])
      expect(poller(driver).tick(agent, 1).to_h).to include("emitted" => 0, "deferred" => true, "cursor" => "5")
      expect(poller(driver).tick(agent, 1).to_h).to eq("key" => key, "rows" => 0, "emitted" => 0, "deferred" => false,
                                                       "suppressed" => false, "cursor" => "5")
      expect(store.get_cursor(key).version).to eq(0)
      expect(driver.queries.map(&:cursor)).to eq(%w[5 5])
    end

    it "hashes the whole row without a dedupe template and refuses rows missing named columns" do
      register("dedupe_key" => nil)
      poller(FakeDatabaseDriver.new([row(1, "10")])).tick(agent, 1)
      expect(sent.first.last["dedupe_key"]).to match(/\Adb:1:sha256:[0-9a-f]{64}\z/)
      register("dedupe_key" => "{{ row.merchant_id }}")
      expect { poller(FakeDatabaseDriver.new([row(2, "20")])).tick(agent, 1) }
        .to raise_error(described_class::Error, /row.merchant_id/)
      expect { poller(FakeDatabaseDriver.new([{ "id" => "3" }])).tick(agent, 1) }
        .to raise_error(described_class::Error, "the query does not return the cursor column failed_at")
    end

    it "sends one batch event and advances only when the gateway accepts it" do
      register("mode" => "batch", "cursor" => { "column" => "failed_at", "initial" => "0" })
      statuses.push(503)
      rows = [row(1, "10"), row(2, nil), row(3, "20"), { "id" => "4", "failed_at" => nil }]
      driver = FakeDatabaseDriver.new(rows, rows)
      expect(poller(driver).tick(agent, 1).to_h).to include("emitted" => 0, "deferred" => true, "cursor" => "0")
      expect(poller(driver).tick(agent, 1).to_h).to include("emitted" => 1, "rows" => 4, "cursor" => "20")
      expect(sent.map { |_, e| e["dedupe_key"] }).to eq(%w[db:1:batch:20 db:1:batch:20])
      expect(sent.last.last["payload"]["rows"].size).to eq(4)
    end

    it "fires a condition once, then consumes rows quietly until the cooldown passes" do
      register("mode" => "condition", "cooldown" => "10m", "cursor" => { "column" => "failed_at", "initial" => "0" })
      driver = FakeDatabaseDriver.new([row(1, "10")], [row(2, "20")], [row(3, "30")])
      expect(poller(driver).tick(agent, 1).to_h).to include("emitted" => 1, "cursor" => "10")
      expect(store.get_cursor(key).last_fired_at).to eq("2026-11-01T12:00:00Z")
      now[0] = Time.utc(2026, 11, 1, 12, 9, 59)
      expect(poller(driver).tick(agent, 1).to_h).to include("emitted" => 0, "suppressed" => true, "cursor" => "20")
      now[0] = Time.utc(2026, 11, 1, 12, 10, 0)
      expect(poller(driver).tick(agent, 1).to_h).to include("emitted" => 1, "cursor" => "30")
      expect(sent.map { |_, e| e["dedupe_key"] }).to eq(%w[db:1:condition:10 db:1:condition:30])
      expect(store.get_cursor(key).to_h).to include("last_fired_at" => "2026-11-01T12:10:00Z", "version" => 3)
    end

    it "fails the tick when another tick moved the cursor first" do
      register("cursor" => { "column" => "failed_at", "initial" => "0" })
      driver = FakeDatabaseDriver.new([row(1, "10")])
      driver.before_rows = lambda do
        store.put_cursor(Fleet::Registry::CursorRecord.new(key: key, value: "99", updated_at: "x"), expected_version: 0)
      end
      expect { poller(driver).tick(agent, 1) }.to raise_error(described_class::Error, /moved during the tick/)
    end

    it "needs Vault, the gateway, a database credential with a role, and a driver" do
      register
      rows = [row(1, "10")]
      expect { poller(FakeDatabaseDriver.new(rows), vault: nil).tick(agent, 1) }
        .to raise_error(described_class::Error, /need Vault/)
      expect { poller(FakeDatabaseDriver.new(rows), gateway: nil).tick(agent, 1) }
        .to raise_error(described_class::Error, /FLEET_GATEWAY_URL/)
      bare = described_class.new(store: store, vault: vault, gateway: gateway, drivers: {})
      expect { bare.tick(agent, 1) }.to raise_error(described_class::Error, "no postgres driver")
      credentials.replace([Fleet::Contracts::CredentialSpec.new(name: "db-ro", engine: "database")])
      register
      expect { poller(FakeDatabaseDriver.new(rows)).tick(agent, 1) }
        .to raise_error(described_class::Error, /not a database credential with a role/)
      credentials.replace([Fleet::Contracts::CredentialSpec.new(name: "other", engine: "database", role: "r")])
      register
      expect { poller(FakeDatabaseDriver.new(rows)).tick(agent, 1) }
        .to raise_error(described_class::Error, /db-ro is not a database credential/)
    end

    it "does not revoke a lease Vault gave no id for" do
      register
      allow(vault).to receive(:lease_database)
        .and_return(Fleet::Control::Vault::DatabaseLease.new(username: "u", password: "p"))
      poller(FakeDatabaseDriver.new).tick(agent, 1)
      expect(vault).not_to have_received(:revoke_lease)
    end
  end
end

RSpec.describe Fleet::Control::DatabasePollTickActivity do
  it "ticks the poller for the agent and trigger index" do
    poller = typed_double(Fleet::Control::DatabasePoller)
    allow(poller).to receive(:tick).and_return(Fleet::Control::DatabasePoller::Result.new(key: "k", emitted: 1))
    out = described_class.new(poller: poller).execute({ "team" => "payments", "name" => "x", "index" => 2 })
    expect(out).to include("key" => "k", "emitted" => 1)
    expect(poller).to have_received(:tick) { |agent, index| expect([agent.to_s, index]).to eq(["payments/x", 2]) }
  end
end

RSpec.describe Fleet::Control::DatabasePollWorkflow do
  it "runs one tick on the control queue without retries" do
    allow(Temporalio::Workflow).to receive(:execute_activity).and_return({ "emitted" => 0 })
    input = { "team" => "payments", "name" => "x", "index" => 0 }
    expect(described_class.new.execute(input)).to eq("emitted" => 0)
    expect(Temporalio::Workflow).to have_received(:execute_activity)
      .with("dbpoll.tick", input, hash_including(task_queue: "control", start_to_close_timeout: 300))
  end
end
