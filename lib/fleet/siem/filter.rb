# typed: strict
# frozen_string_literal: true

require "digest"
require "time"
require "sorbet-runtime"
require "fleet/redaction"
require "fleet/siem/feed"

module Fleet
  module Siem
    # Decides which audit events reach the SIEM and what of them: each event gets a
    # security category, and only the configured categories (plus any extra kinds) pass.
    # Detail paths in `redact` are replaced, paths in `hash` become `sha256:<16 hex>` (a
    # Vault token accessor stays correlatable without being usable), and everything else
    # goes through Fleet::Redaction, so a secret-named key or a secret-looking value never
    # leaves. Credentials appear by name and lease accessor only; the audit trail never
    # holds their values.
    class Filter
      extend T::Sig

      # Audit kinds per category. `policy` is computed: a tool call a policy decided on.
      KINDS = T.let({
        "approval" => %w[approval.requested approval.decided approval_decided slack.approval_decided],
        "credential" => %w[credential_issued credential_revoked],
        "quota" => %w[trigger_rejected],
        "admin" => %w[run.signaled slack.cancel],
        "reaper" => %w[reaper.closed_pending reaper.closed_orphan reaper.swept reaper.local_sandbox_stopped
                       reaper.kubernetes_sandbox_deleted reaper.spend_reconciled],
        "chargeback" => %w[chargeback.closed chargeback.exported],
        "run" => %w[trigger_accepted run_started run_finished launch_failed trigger_duplicate_event
                    trigger_deduplicated]
      }.freeze, T::Hash[String, T::Array[String]])

      OUTCOMES = T.let({
        "credential_issued" => "issued", "credential_revoked" => "revoked", "trigger_rejected" => "refused",
        "reaper.closed_pending" => "closed", "reaper.closed_orphan" => "closed", "reaper.swept" => "stopped",
        "reaper.local_sandbox_stopped" => "stopped", "reaper.kubernetes_sandbox_deleted" => "deleted",
        "reaper.spend_reconciled" => "reconciled", "chargeback.closed" => "closed",
        "chargeback.exported" => "exported"
      }.freeze, T::Hash[String, String])

      CATEGORIES = T.let((KINDS.keys + ["policy"]).freeze, T::Array[String])
      DEFAULT_CATEGORIES = %w[approval policy credential quota admin reaper chargeback].freeze
      # Tool arguments, and policy reasons, which can quote them (a shell command).
      DEFAULT_REDACT = %w[arguments call.arguments decision.reason].freeze
      DEFAULT_HASH = %w[accessor].freeze

      class ConfigError < StandardError; end

      sig do
        params(categories: T::Array[String], kinds: T::Array[String], redact: T::Array[String],
               hash: T::Array[String]).void
      end
      def initialize(categories: DEFAULT_CATEGORIES, kinds: [], redact: DEFAULT_REDACT, hash: DEFAULT_HASH)
        unknown = categories - CATEGORIES
        raise ConfigError, "unknown SIEM categories: #{unknown.join(', ')}" if unknown.any?

        @categories = categories
        @kinds = kinds
        @redact = T.let(redact.map { |path| path.split(".") }, T::Array[T::Array[String]])
        @hash = T.let(hash.map { |path| path.split(".") }, T::Array[T::Array[String]])
      end

      # The SIEM record for an entry, or nil when the filter drops it.
      sig { params(entry: Entry).returns(T.nilable(T::Hash[String, T.untyped])) }
      def record(entry)
        event = entry.event
        category = self.class.category(event)
        return nil unless (category && @categories.include?(category)) || extra_kind?(event.kind)

        { "id" => entry.id, "source" => "fleet", "ts_ms" => self.class.epoch_ms(event.created_at),
          "kind" => event.kind, "category" => category || "audit", "outcome" => self.class.outcome(event),
          "actor" => Redaction.scrub(event.actor), "run_id" => event.run_id, "detail" => detail(event.detail) }
      end

      # The security category of an audit event, nil for ones that have none.
      sig { params(event: Registry::AuditEvent).returns(T.nilable(String)) }
      def self.category(event)
        return "policy" if event.kind == "tool_call" && policy_decided?(event.detail)

        KINDS.find { |_, kinds| kinds.include?(event.kind) }&.first
      end

      # A tool call a policy (or an approver) stopped, one sent for approval, or one a policy
      # decided anything but a plain allow for.
      sig { params(detail: T::Hash[String, T.untyped]).returns(T::Boolean) }
      def self.policy_decided?(detail)
        decision = detail["decision"]
        denied?(detail) || detail["status"] == "awaiting_approval" ||
          (decision.is_a?(Hash) && decision["action"] != "allow")
      end

      # The call was not run: its record says denied (the sandbox's status, or the run's).
      sig { params(detail: T::Hash[String, T.untyped]).returns(T::Boolean) }
      def self.denied?(detail) = detail["status"] == "denied" || detail["result_status"] == "denied"

      # What happened, in one word, where the event says.
      sig { params(event: Registry::AuditEvent).returns(T.nilable(String)) }
      def self.outcome(event)
        detail = event.detail
        approved = detail["approved"]
        return approved ? "approved" : "denied" if [true, false].include?(approved)
        return "denied" if event.kind == "tool_call" && denied?(detail)

        decision = detail["decision"]
        return decision["action"].to_s if decision.is_a?(Hash) && decision["action"]

        OUTCOMES[event.kind]
      end

      # ISO8601 to integer epoch milliseconds; nil when it does not parse.
      sig { params(iso: String).returns(T.nilable(Integer)) }
      def self.epoch_ms(iso)
        (Time.iso8601(iso).to_r * 1000).floor
      rescue ArgumentError
        nil
      end

      private

      sig { params(kind: String).returns(T::Boolean) }
      def extra_kind?(kind)
        @kinds.any? do |pattern|
          pattern.end_with?("*") ? kind.start_with?(pattern.delete_suffix("*")) : kind == pattern
        end
      end

      sig { params(detail: T::Hash[String, T.untyped]).returns(T::Hash[String, T.untyped]) }
      def detail(detail)
        out = Redaction.scrub(detail)
        @redact.each { |path| replace(out, path) { Redaction::REDACTED } }
        @hash.each { |path| replace(out, path) { |value| "sha256:#{Digest::SHA256.hexdigest(value.to_s)[0, 16]}" } }
        out
      end

      # Replaces the value at `path` (when present) with the block's answer.
      sig do
        params(hash: T::Hash[String, T.untyped], path: T::Array[String],
               blk: T.proc.params(value: T.untyped).returns(String))
          .void
      end
      def replace(hash, path, &blk)
        *parents, last = path
        target = parents.reduce(T.let(hash, T.untyped)) { |node, key| node.is_a?(Hash) ? node[key] : nil }
        target[last] = blk.call(target[last]) if target.is_a?(Hash) && target.key?(last)
      end
    end
  end
end
