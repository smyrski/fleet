# typed: strict
# frozen_string_literal: true

require "digest"
require "json"
require "logger"
require "time"
require "sorbet-runtime"
require "fleet/appa_identity"
require "fleet/call_credentials"
require "fleet/contracts"
require "fleet/registry"
require "fleet/taint"
require "fleet/control/notifier"
require "fleet/gateway/http_error"
require "fleet/gateway/ids"

module Fleet
  module Gateway
    # The Fleet approval authority for OpenAPPA (design §9.6, §14, ADR-0008): the runtime
    # consults it when a blocked tool call is offered the `fleet-approval` remedy, and it
    # answers at once from the registry's approval records. Approval covers that one call.
    #
    # When the workflow already raised an approval for the same call and arguments, the
    # answer comes from it. Otherwise the endpoint records an approval request of its own
    # (`<run>:appa:<digest of tool and arguments>`), posts it to the run's Slack thread like
    # a workflow-raised one (the notifier's approval message, once per request id), and
    # answers "pending" with the request id (PENDING_STATUS, REQUEST_HEADER). OpenAPPA reads
    # any non-2xx as no answer (appa-runtime/src/external.rs `post`): the call stays blocked
    # and the offer stands. The sandbox reports the remedy call back to the workflow as
    # awaiting that approval, and the workflow waits for it durably (`waiting_approval`, the
    # plan's timeout policy). A decision (a Slack button, the UI or the signals endpoint) is
    # recorded here (`record_decision`) and signaled to the run's workflow, which executes
    # the remedy again: the repeated consult names the same tool and arguments (offer ids
    # change on every proposal, the call does not), so it finds the decided record and is
    # answered from it. A consult repeated after an undecided request expired renews its
    # expiry atomically and posts nothing twice.
    #
    # Wire (OpenAPPA v0.38.1: appa-runtime/src/consult.rs, external.rs; ADR-0008 appendix):
    #
    #   POST /appa/authority, forwarded unchanged by the run's sandbox relay
    #   (Fleet::Sandbox::Appa::Relay), which adds Authorization: Bearer <run token>
    #   { "version": 1, "kind": "authority", "name": "fleet-approval",
    #     "declaration": { "hint": "...", "permits": { "trust_below"?, "audience_missing"?,
    #                                                  "effects_containing": [], "attention": [] } },
    #     "artifact": { "tool": "<canonical id>", "arguments": {...},
    #                   "requirements": [ {"kind": "trust", "required": "trusted"}
    #                                   | {"kind": "audience", "required": "public" | [...]}
    #                                   | {"kind": "effect", "excludes": "..."}
    #                                   | {"kind": "attention", "mark": "..."} ] } }
    #   -> 200 { "version": 1, "answer": { "ruling": "approve" | "deny", "reason"?: "..." } }
    #   -> 409 { "error": "...", "request_id": "..." }   pending: no answer upstream
    #
    # The consult names no session, call id or label, so the run comes from the bearer
    # token (Fleet::AppaIdentity.run_token) and the call is matched by tool and arguments.
    # Envelope and answer are deny_unknown_fields upstream, so the approval request id
    # travels in the X-Fleet-Approval-Request header.
    class Authority
      extend T::Sig

      NAME = "fleet-approval"
      ID_MARKER = AppaIdentity::APPROVAL_MARKER
      APPROVE = "approve"
      DENY = "deny"
      VERSION = 1
      REQUEST_HEADER = AppaIdentity::APPROVAL_HEADER
      PENDING_STATUS = AppaIdentity::PENDING_STATUS
      # The expiry of a request whose run's plan cannot be read (ApprovalSpec's default).
      DEFAULT_TIMEOUT_SECONDS = 1800

      Signal = T.type_alias { T.proc.params(run_id: String, payload: T::Hash[String, T.untyped]).returns(T::Boolean) }

      class Request < T::Struct
        const :authority, String
        const :run_id, String
        const :call, Contracts::ToolCall
        const :explanation, String
        # The call needs more trust than the run holds (a `trust` requirement): taint.
        const :needs_trust, T::Boolean, default: false
      end

      # The ruling, or none yet (pending), and the approval request it was read from.
      class Answer < T::Struct
        extend T::Sig

        const :ruling, T.nilable(String)
        const :reason, String
        const :request_id, String

        sig { returns(T::Boolean) }
        def pending?
          ruling.nil?
        end

        sig { returns(Integer) }
        def status
          pending? ? PENDING_STATUS : 200
        end

        sig { returns(T::Hash[String, T.untyped]) }
        def to_wire
          return { "error" => reason, "request_id" => request_id } if pending?

          { "version" => VERSION, "answer" => { "ruling" => ruling, "reason" => reason } }
        end
      end

      # Reads a consult for the run the caller's token named. The Fleet call id is derived
      # from the tool and arguments, which is all a consult identifies a call by.
      sig { params(body: T::Hash[String, T.untyped], run_id: String).returns(Request) }
      def self.parse(body, run_id)
        artifact = body["artifact"]
        unless body["version"] == VERSION && body["kind"] == "authority" && artifact.is_a?(Hash)
          raise HttpError.new(400, "expected an OpenAPPA authority consult (version 1)")
        end

        tool = AppaIdentity.fleet_name(artifact["tool"].to_s)
        raise HttpError.new(400, "authority consult names no Fleet tool: #{artifact['tool'].inspect}") if tool.nil?

        arguments = artifact["arguments"].is_a?(Hash) ? artifact["arguments"] : {}
        requirements = Array(artifact["requirements"])
        Request.new(authority: body["name"].to_s, run_id: run_id,
                    call: Contracts::ToolCall.new(id: call_id(tool, arguments), name: tool, arguments: arguments),
                    explanation: explain(requirements), needs_trust: requirements.any? { |r| trust?(r) })
      end

      sig { params(requirements: T::Array[T.untyped]).returns(String) }
      def self.explain(requirements)
        requirements.filter_map { |r| requirement(r) }.join("; ")
      end

      sig { params(tool: String, arguments: T::Hash[String, T.untyped]).returns(String) }
      def self.call_id(tool, arguments)
        "appa_#{Digest::SHA256.hexdigest(JSON.generate([tool, canonical(arguments)]))[0, 16]}"
      end

      # A JSON value with every object's keys as sorted strings, so equal arguments compare
      # equal however they were spelled.
      sig { params(value: T.untyped).returns(T.untyped) }
      def self.canonical(value)
        case value
        when Hash then value.to_h { |k, v| [k.to_s, canonical(v)] }.sort.to_h
        when Array then value.map { |v| canonical(v) }
        else value
        end
      end

      sig { params(entry: T.untyped).returns(T::Boolean) }
      def self.trust?(entry)
        entry.is_a?(Hash) && entry["kind"] == "trust"
      end

      # One requirement in words, for the approval request a person reads.
      sig { params(entry: T.untyped).returns(T.nilable(String)) }
      def self.requirement(entry)
        return nil unless entry.is_a?(Hash)

        case entry["kind"]
        when "trust" then "needs #{entry['required']} data"
        when "audience" then "shares with #{Array(entry['required']).join(', ')}"
        when "effect" then "repeats #{entry['excludes']}"
        when "attention" then "needs #{entry['mark']}"
        end
      end

      # Whether a request id is one this endpoint created (and records decisions for).
      sig { params(request_id: String).returns(T::Boolean) }
      def self.owns?(request_id)
        AppaIdentity.authority_request?(request_id)
      end

      # `notifier` posts the approval message (the gateway's Slack sink when Slack is
      # configured). `signal` delivers an `approval` signal to the run's workflow and says
      # whether it was delivered (Runtime wires it to the launcher); nil signals nothing.
      sig do
        params(store: Registry::Store, notifier: T.nilable(Control::Notifier), logger: T.nilable(Log),
               signal: T.nilable(Signal), now: T.proc.returns(Time)).void
      end
      def initialize(store:, notifier: nil, logger: nil, signal: nil, now: -> { Time.now.utc })
        @store = store
        @notifier = T.let(notifier || Control::Notifier.new, Control::Notifier)
        @logger = T.let(logger || Logger.new($stderr), Log)
        @signal = signal
        @now = now
      end

      # Answers at once: the ruling of a decided request, or pending (no answer upstream)
      # with the id of the request a person still has to decide.
      sig { params(request: Request).returns(Answer) }
      def decide(request)
        raise HttpError.new(400, "unknown authority #{request.authority}") unless request.authority == NAME

        run = @store.get_run(request.run_id) or raise HttpError.new(404, "unknown run #{request.run_id}")
        plan = @store.find_agent_version(run.agent, bundle_hash: run.bundle_hash)&.plan
        record = existing(request)
        record = record.nil? ? open_request(request, run, plan) : renew(record, plan)
        id = record.request.id
        decision = record.decision
        return Answer.new(ruling: nil, reason: "approval #{id} awaits a decision", request_id: id) if decision.nil?

        verdict, verb = decision.approved ? [APPROVE, "approved"] : [DENY, "denied"]
        note = decision.note ? ": #{decision.note}" : ""
        Answer.new(ruling: verdict, reason: "#{verb} by #{decision.approver}#{note}", request_id: id)
      end

      # Records a decision for a request this endpoint opened, then signals it to the run's
      # workflow, which waits on it when the request came from the run's own remedy call.
      # (A workflow-raised request's decision is a signal only; the workflow records it
      # through the approval.record_decision activity.) The write is conditional on the
      # request being undecided, so of two deciders racing exactly one wins; repeating the
      # recorded decision is a no-op, and a different one is refused (409).
      sig { params(run_id: String, payload: T::Hash[String, T.untyped]).returns(Contracts::ApprovalDecision) }
      def record_decision(run_id, payload)
        decision = begin
          Contracts::ApprovalDecision.from_hash(payload)
        rescue StandardError
          raise HttpError.new(400, "approval decision needs request_id, approved and approver")
        end
        record = @store.find_approval(decision.request_id)
        if record.nil? || record.request.run_id != run_id
          raise HttpError.new(404, "unknown approval #{decision.request_id}")
        end

        unless @store.decide_approval(decision)
          # Rows are never deleted, so the request is there, decided by whoever won.
          previous = T.must(@store.find_approval(decision.request_id)).decision
          return previous if previous && previous.to_h == decision.to_h

          raise HttpError.new(409, "approval #{decision.request_id} already decided by #{previous&.approver}")
        end
        audit(run_id, "approval.decided", { "request_id" => decision.request_id, "approved" => decision.approved,
                                            "note" => decision.note, "source" => "appa" }, actor: decision.approver)
        signal(run_id, decision)
        decision
      end

      private

      # The latest approval for the same tool with the same arguments in this run.
      sig { params(request: Request).returns(T.nilable(Registry::ApprovalRecord)) }
      def existing(request)
        call = request.call
        wanted = self.class.canonical(call.arguments)
        @store.approvals_for_run(request.run_id).reverse.find do |a|
          a.request.call.name == call.name && self.class.canonical(a.request.call.arguments) == wanted
        end
      end

      # Opens the request in the shape the workflow's approval.request activity writes (the
      # ApprovalRequest with the run's turn, approvers and channel from its plan and the
      # credential the call runs with, the same approval message, and an
      # `approval.requested` audit event with the same detail keys), plus `source: appa`, so
      # anything that follows workflow-raised approvals (Slack, the UI) follows these too.
      # The row is written before the message goes out, so a click always finds it.
      sig do
        params(request: Request, run: Registry::RunRecord, plan: T.nilable(Contracts::RunPlan))
          .returns(Registry::ApprovalRecord)
      end
      def open_request(request, run, plan)
        approval = approval_request(request, run, plan)
        record = Registry::ApprovalRecord.new(request: approval, created_at: @now.call.iso8601)
        @store.record_approval(record)
        sink = notify(approval)
        risk = plan&.tools&.find { |t| t.name == request.call.name }&.risk
        audit(request.run_id, "approval.requested",
              { "request_id" => approval.id, "call" => request.call.to_h, "credential" => approval.credential,
                "risk" => risk, "sink" => sink, "duplicate" => false, "source" => "appa",
                "tainted_by" => approval.tainted_by })
        record
      end

      # A repeated consult for a request this endpoint opened and nobody decided yet: the
      # expiry moves out by another timeout when it has passed (so a click on the message
      # works again), and the message is delivered again, which the notifier's idempotency
      # key turns into a no-op once it was posted. The renewal is one conditional write
      # (Store#renew_approval), so a decision recorded in the same instant is kept and
      # answered. Workflow-raised and decided records are answered as they are.
      sig do
        params(record: Registry::ApprovalRecord, plan: T.nilable(Contracts::RunPlan)).returns(Registry::ApprovalRecord)
      end
      def renew(record, plan)
        request = record.request
        return record unless self.class.owns?(request.id) && record.decision.nil?

        if Time.iso8601(request.expires_at) <= @now.call
          request = Contracts::ApprovalRequest.from_hash(request.to_h.merge("expires_at" => expiry(plan)))
          return T.must(@store.find_approval(request.id)) unless @store.renew_approval(request)

          record = Registry::ApprovalRecord.new(request: request, created_at: record.created_at)
        end
        notify(request)
        record
      end

      # Delivers the approval message; returns the sink that delivered it, or nil when it
      # could not be delivered (logged: the request still stands and can be decided from the
      # UI or the CLI, and the next consult tries again).
      sig { params(request: Contracts::ApprovalRequest).returns(T.nilable(String)) }
      def notify(request)
        @notifier.deliver(Control::Notifier::Message.approval(request))
      rescue StandardError => e
        @logger.warn("appa authority could not post approval #{request.id}: #{e.class}: #{e.message}")
        nil
      end

      # The plan's approval timeout from now, which is how long the workflow waits too.
      sig { params(plan: T.nilable(Contracts::RunPlan)).returns(String) }
      def expiry(plan)
        Time.at(@now.call.to_i + (plan&.approvals&.timeout_seconds || DEFAULT_TIMEOUT_SECONDS)).utc.iso8601
      end

      # Tells the run's workflow; one that is not waiting on this request ignores it. Never
      # fatal: the decision is recorded, and a workflow that missed it applies its timeout
      # policy (the approval.record_decision activity then keeps the recorded decision).
      sig { params(run_id: String, decision: Contracts::ApprovalDecision).void }
      def signal(run_id, decision)
        deliver = @signal
        return if deliver.nil?

        delivered = deliver.call(run_id, decision.to_h)
        @logger.info("appa authority decision #{decision.request_id} signaled to the run: #{delivered}")
      rescue StandardError => e
        @logger.warn("appa authority could not signal #{decision.request_id}: #{e.class}: #{e.message}")
      end

      sig do
        params(request: Request, run: Registry::RunRecord, plan: T.nilable(Contracts::RunPlan))
          .returns(Contracts::ApprovalRequest)
      end
      def approval_request(request, run, plan)
        reason = ["OpenAPPA asks the #{NAME} authority", request.explanation].reject(&:empty?).join(": ")
        tainted_by = request.needs_trust && plan ? untrusted_inputs(request.run_id, plan) : []
        reason += "; the run read untrusted input (#{tainted_by.join('; ')})" unless tainted_by.empty?
        # The credentials the call runs with (CallCredentials).
        credential = plan && CallCredentials.label(plan, request.call)
        Contracts::ApprovalRequest.new(
          id: "#{request.run_id}#{ID_MARKER}#{request.call.id}", run_id: request.run_id, turn: run.turns,
          call: request.call, reason: reason, expires_at: expiry(plan), credential: credential,
          approvers: plan&.approvals&.approvers || [], channel: plan&.approvals&.channel || plan&.output_channel,
          tainted_by: tainted_by
        )
      end

      # Why the runtime found the run's trust too low (design §16 "Taint escalation"): its
      # finished calls of tools whose contract lowers trust, replayed from the registry the
      # way the workflow follows them (Fleet::Taint), after the taint the run started with
      # (its `taint.start` audit event: the trigger, or what a subagent inherited).
      sig { params(run_id: String, plan: Contracts::RunPlan).returns(T::Array[String]) }
      def untrusted_inputs(run_id, plan)
        finished = @store.tool_calls_for_run(run_id).select { |c| c.status == "finished" }.map { |c| [c.turn, c.call] }
        started = @store.audit_for_run(run_id).find { |e| e.kind == Taint::START_AUDIT }&.detail || {}
        Taint.replay(plan.taint, finished, [started["trust"], Array(started["tainted_by"]).map(&:to_s)]).last
      end

      sig do
        params(run_id: String, kind: String, detail: T::Hash[String, T.untyped], actor: String).void
      end
      def audit(run_id, kind, detail, actor: "platform")
        @store.record_audit(Registry::AuditEvent.new(run_id: run_id, kind: kind, actor: actor, detail: detail,
                                                     created_at: @now.call.iso8601))
      end
    end
  end
end
