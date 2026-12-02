# typed: strict
# frozen_string_literal: true

require "digest"

module Gateway
  # Webhook ingress (design §7.1): Alertmanager v4, Grafana unified alerting, PagerDuty v3,
  # a generic HMAC-signed source, and the database pollers and queue consumers of the
  # control worker.
  class WebhooksController < BaseController
    extend T::Sig

    # POST /webhooks/alertmanager/:team/:agent — one trigger per alert; resolved alerts
    # signal the running workflow instead of starting a run.
    sig { void }
    def alertmanager
      body = authenticate!(Fleet::Gateway::Alertmanager::SOURCE, methods: %i[bearer hmac])
      payload = parse_object(body)
      render_alerts(Fleet::Gateway::Alertmanager.events(payload, agent: agent_ref, received_at: Fleet::Gateway::Ids.now))
    end

    # POST /webhooks/grafana/:team/:agent — a Grafana webhook contact point; same handling as
    # Alertmanager.
    sig { void }
    def grafana
      body = authenticate!(Fleet::Gateway::Grafana::SOURCE, methods: %i[bearer hmac])
      payload = parse_object(body)
      render_alerts(Fleet::Gateway::Grafana.events(payload, agent: agent_ref, received_at: Fleet::Gateway::Ids.now))
    end

    # POST /webhooks/pagerduty/:team/:agent — a PagerDuty v3 webhook subscription (design
    # §7.6), verified by its X-PagerDuty-Signature. A matching incident event starts a run;
    # later events of the incident signal it; pings and filtered events answer 200.
    sig { void }
    def pagerduty
      body = raw_body
      signature = request.headers[Fleet::Gateway::Pagerduty::SIGNATURE_HEADER]
      admit!(Fleet::Gateway::Pagerduty::SOURCE, runtime.auth.pagerduty_signed?(agent_ref, signature: signature,
                                                                                          body: body))
      router = Fleet::Gateway::PagerdutyIngress.new(ingress)
      respond_with_outcome(router.deliver(parse_object(body), agent: agent_ref, received_at: Fleet::Gateway::Ids.now))
    end

    # POST /webhooks/generic/:team/:agent — the JSON body is the payload; dedupe from the
    # X-Fleet-Dedupe-Key header or the body hash.
    sig { void }
    def generic
      body = authenticate!("generic", methods: [:hmac])
      header = request.headers["X-Fleet-Dedupe-Key"].to_s.strip
      event = Fleet::Contracts::TriggerEvent.new(
        id: Fleet::Gateway::Ids.event_id, source: "generic", received_at: Fleet::Gateway::Ids.now, agent: agent_ref,
        dedupe_key: header.empty? ? "sha256:#{Digest::SHA256.hexdigest(body)}" : header,
        caller: Fleet::Contracts::Caller.new(type: "service", id: "generic"), payload: parse_object(body)
      )
      respond_with_outcome(ingress.accept(event))
    end

    # POST /webhooks/database/:team/:agent — one event from a database poller (design §7.4),
    # HMAC-signed with the `database` source secret. The poller derives the event id and
    # dedupe key from the rows, so a re-emitted tick arrives as the same event and starts
    # nothing new. `trigger_index` names the trigger whose `concurrency.max_parallel` (read
    # from the active version) narrows the gateway's limit.
    sig { void }
    def database
      body = parse_object(authenticate!("database", methods: [:hmac]))
      id, dedupe, poller, payload = body.values_at("id", "dedupe_key", "poller", "payload")
      unless [id, dedupe, poller].all? { |v| v.is_a?(String) && !v.empty? } && payload.is_a?(Hash)
        raise Fleet::Gateway::HttpError.new(400, "id, dedupe_key, poller and payload are required")
      end

      event = Fleet::Contracts::TriggerEvent.new(
        id: id, source: "database", received_at: Fleet::Gateway::Ids.now, agent: agent_ref, dedupe_key: dedupe,
        caller: Fleet::Contracts::Caller.new(type: "schedule", id: poller), payload: payload,
        labels: Fleet::Gateway::Alertmanager.string_map(body["labels"])
      )
      respond_with_outcome(ingress.accept(event, trigger_index: body["trigger_index"]))
    end

    # POST /webhooks/queue/:team/:agent — one message from a queue consumer of the control
    # worker (design §7.5), HMAC-signed with the `queue` source secret. The active version's
    # trigger `trigger_index` maps the message and derives its dedupe key; a message it cannot
    # map is recorded as a rejected event and answered 422, which tells the consumer to drop it.
    sig { void }
    def queue
      body = parse_object(authenticate!(Fleet::Gateway::QueueMessage::SOURCE, methods: [:hmac]))
      triggers = ingress.agent_version(agent_ref).triggers
      built = Fleet::Gateway::QueueMessage.build(body, agent: agent_ref, triggers: triggers,
                                                       received_at: Fleet::Gateway::Ids.now)
      invalid = built.invalid
      event = built.event
      outcome = invalid ? ingress.refuse(event, invalid) : ingress.accept(event, trigger_index: body["trigger_index"])
      respond_with_outcome(outcome)
    end

    private

    # Firing alerts start runs; resolved ones signal the run they belong to. A 503 for any
    # alert wins so the sender retries the batch; otherwise the highest status is returned.
    sig { params(events: T::Array[Fleet::Contracts::TriggerEvent]).void }
    def render_alerts(events)
      outcomes = events.map do |event|
        Fleet::Gateway::Alertmanager.resolved?(event) ? ingress.signal_update(event) : ingress.accept(event)
      end
      statuses = outcomes.map(&:status)
      status = statuses.include?(503) ? 503 : (statuses.max || 200)
      render json: { results: outcomes.map(&:body) }, status: status
    end
  end
end
