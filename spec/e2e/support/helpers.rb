# typed: false
# frozen_string_literal: true

require "json"
require "securerandom"
require "yaml"
require "fleet/controller/deployer"

module E2E
  # Included in every `:e2e` example group (spec/e2e/e2e_helper.rb). See docs/e2e.md for a
  # walkthrough; every helper talks to the real processes or reads Postgres directly.
  module Helpers
    AGENTS = File.expand_path("../agents", __dir__)
    TERMINAL = %w[succeeded failed canceled budget_exhausted].freeze
    RUN_TIMEOUT_MS = 120_000

    def stack = Stack.instance
    def fake_llm = (@fake_llm ||= FakeLLMClient.new(stack.fake_llm_url))
    def gateway = (@gateway ||= GatewayClient.new(stack.gateway_url))
    def fake_slack = (@fake_slack ||= FakeSlackClient.new(stack.fake_slack_url))
    def fake_sts = (@fake_sts ||= FakeStsClient.new(stack.fake_sts_url))
    def fake_otlp = (@fake_otlp ||= FakeOtlpClient.new(stack.fake_otlp_url))
    def fake_siem = (@fake_siem ||= FakeSiemClient.new(stack.fake_siem_url))
    def fake_finance = (@fake_finance ||= FakeFinanceClient.new(stack.fake_finance_url))
    def store = (@store ||= Fleet::Registry::ActiveRecordStore.new)

    # ---- agents

    # Builds the agent directory into a bundle under tmp/e2e/bundles and deploys it the way
    # the controller does on merge (Rollout::Manager#deploy): the active version, or a canary
    # when its agent.yaml says `metadata.rollout: canary`. `dir` is a path or the name of a
    # directory under spec/e2e/agents. Returns the Registry::AgentVersionRecord.
    def deploy_agent(dir = "e2e-echo")
      path = File.directory?(dir) ? File.expand_path(dir) : File.join(AGENTS, dir)
      Deployments.deploy(path, out_dir: stack.bundle_root, store: store)
    end

    # ---- triggers

    # An Alertmanager v4 webhook body with one alert. `status` is "firing" or "resolved".
    def alertmanager_payload(fingerprint: SecureRandom.hex(8), status: "firing", labels: {}, annotations: {})
      alert_labels = { "alertname" => "E2EAlert", "namespace" => "e2e", "severity" => "warning" }.merge(labels)
      alert = { "status" => status, "labels" => alert_labels, "annotations" => annotations,
                "startsAt" => "2026-11-01T00:00:00Z", "fingerprint" => fingerprint }
      alert["endsAt"] = "2026-11-01T00:05:00Z" if status == "resolved"
      { "version" => "4", "receiver" => "fleet", "status" => status, "groupKey" => "{}:{alertname=\"E2EAlert\"}",
        "groupLabels" => { "alertname" => "E2EAlert" }, "commonLabels" => alert_labels, "alerts" => [alert] }
    end

    # A Grafana unified-alerting webhook body: Alertmanager's shape plus Grafana's fields.
    def grafana_payload(fingerprint: SecureRandom.hex(8), status: "firing", labels: {})
      alertmanager_payload(fingerprint: fingerprint, status: status, labels: labels).merge(
        "orgId" => 1, "title" => "[#{status.upcase}] E2EAlert", "state" => status == "firing" ? "alerting" : "ok",
        "message" => "E2E alert from Grafana"
      )
    end

    PAGERDUTY_FIXTURES = File.expand_path("../fixtures/pagerduty", __dir__)

    # A PagerDuty v3 webhook delivery from spec/e2e/fixtures/pagerduty (`incident_triggered`,
    # `incident_acknowledged`, `incident_resolved`, `incident_annotated`, `pagey_ping`) about
    # `incident_id`, with a fresh event id unless one is given and `data` merged over the
    # incident's fields.
    def pagerduty_payload(name, incident_id:, event_id: "01#{SecureRandom.hex(12).upcase}", **data)
      body = JSON.parse(File.read(File.join(PAGERDUTY_FIXTURES, "#{name}.json")))
      event = body.fetch("event")
      event["id"] = event_id
      target = event["data"]["type"] == "incident" ? event["data"] : event["data"]["incident"]
      target&.merge!("id" => incident_id, **data.transform_keys(&:to_s))
      body
    end

    # ---- runs

    # Polls Postgres until the run reaches a terminal status (or `status`, when given) and
    # returns the Registry::RunRecord. Fails with the process logs on timeout.
    def wait_for_run(run_id, status: nil, timeout_ms: RUN_TIMEOUT_MS)
      E2E.wait_until(timeout_ms: timeout_ms, message: "run #{run_id} to reach #{status || 'a terminal status'}") do
        run = store.get_run(run_id)
        run if run && (status ? run.status == status : TERMINAL.include?(run.status))
      end
    end

    # Waits for the Temporal workflow to close and returns its result (the RunOutcome hash).
    def wait_for_workflow(workflow_id, timeout_ms: RUN_TIMEOUT_MS)
      handle = temporal.workflow_handle(workflow_id)
      waiter = Thread.new { handle.result }
      raise Error, "workflow #{workflow_id} did not finish within #{timeout_ms}ms" unless waiter.join(Rational(
                                                                                                        timeout_ms, 1000
                                                                                                      ))

      waiter.value
    end

    def temporal
      @temporal ||= Temporalio::Client.connect(stack.temporal_address, "default")
    end

    # ---- Postgres reads (the registry as the workers wrote it)

    def run_row(run_id) = store.get_run(run_id)

    # The transcript in order: Registry::MessageRecords for the run's current epoch.
    def transcript(run_id)
      epoch = store.get_run(run_id)&.epoch || 0
      store.messages(run_id, epoch: epoch)
    end

    # Cost ledger rows for the run, oldest turn first, with `usage` parsed.
    def costs(run_id)
      ::Registry::Cost.where(run_id: run_id).order(:turn).map do |row|
        row.attributes.merge("usage" => JSON.parse(row.attributes["usage"]))
      end
    end

    def audit_events(run_id) = store.audit_for_run(run_id)

    # The Postgres type of a registry column as information_schema names it ("bigint"), or
    # nil when the column does not exist.
    def column_type(table, column)
      ::Registry::Cost.with_connection do |connection|
        connection.select_value("SELECT data_type FROM information_schema.columns " \
                                "WHERE table_schema = 'public' AND table_name = #{connection.quote(table)} " \
                                "AND column_name = #{connection.quote(column)}")
      end
    end

    # Trigger events as persisted by the gateway (accepted, rejected, and resolve signals).
    def trigger_events(dedupe_key: nil)
      events = store.trigger_events
      dedupe_key ? events.select { |e| e.event.dedupe_key == dedupe_key } : events
    end

    # A PG connection to the separate source database (compose service `source-db`), for
    # database-trigger specs. Closed after each example.
    def source_db
      require "pg"
      @source_db ||= PG.connect(stack.source_database_url)
    end

    def close_e2e_connections
      @source_db&.close
      @source_db = nil
    end
  end

  # Bundles an agent directory and registers it (Fleet::Controller::Deployer), once per
  # directory per suite run.
  module Deployments
    @cache = {}

    def self.deploy(path, out_dir:, store:)
      @cache[path] ||= register(path, out_dir: out_dir, store: store)
    end

    # Builds and registers without the cache: for a registry other than the stack's (the
    # platform image spec's own database).
    def self.register(path, out_dir:, store:)
      Fleet::Controller::Deployer.new(store: store, out_dir: out_dir, actor: "e2e").deploy(path)
    end
  end
end
