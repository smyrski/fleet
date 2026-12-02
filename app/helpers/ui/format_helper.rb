# typed: strict
# frozen_string_literal: true

module Ui
  # Presentation helpers for the web UI views: money, times, hashes, badges, and compact
  # renderings of contract structs. Views stay logic-free so every branch lives here, under
  # coverage. Money is integer micro-USD everywhere (`*_usd_micros` fields), formatted with
  # integer division only (`Fleet::Money.format_usd`).
  module FormatHelper
    extend T::Sig
    include ActionView::Helpers::TagHelper

    BLOB_PREFIX = "blob:"
    DETAIL_LIMIT = 240

    DISPLAY_PLACES = 4

    # Micro-USD rounded half up to four decimals, e.g. 12_345 => "$0.0123".
    sig { params(micros: Integer).returns(String) }
    def usd(micros)
      Fleet::Money.format_usd(micros, places: DISPLAY_PLACES)
    end

    # How much of a monthly quota this month's spend uses, in whole percent (rounded down).
    sig { params(month: Integer, quotas: T.nilable(Fleet::Contracts::QuotaSpec)).returns(String) }
    def quota_use(month, quotas)
      cap = quotas&.monthly_usd_micros
      return "no monthly quota" if cap.nil?

      return "#{usd(month)} of #{usd(cap)}" unless cap.positive?

      "#{month * 100 / cap}% of #{usd(cap)}"
    end

    # Spend against a team cap: "120% of $2.5000" (whole percent, rounded down), the plain
    # amounts for a zero cap, or "no cap".
    sig { params(used: Integer, cap: T.nilable(Integer)).returns(String) }
    def cap_use(used, cap)
      return "no cap" if cap.nil?

      percent = SpendRow.percent(used, cap)
      percent.nil? ? "#{usd(used)} of #{usd(cap)}" : "#{percent}% of #{usd(cap)}"
    end

    sig { params(cap: Fleet::Gateway::TeamCap).returns(String) }
    def critical_bypass_note(cap)
      return "Critical triggers start past the team cap." if cap.critical_bypass

      "Critical triggers are refused at the team cap too."
    end

    # The share of a call's prompt served from the provider's cache: cache reads over all
    # input (uncached, read and written), in whole percent rounded down; a dash for a call
    # with no input tokens.
    sig { params(usage: Fleet::Contracts::Usage).returns(String) }
    def cache_hit(usage)
      prompt = usage.input_tokens + usage.cached_tokens + usage.cache_creation_tokens
      prompt.positive? ? "#{usage.cached_tokens * 100 / prompt}%" : "—"
    end

    sig { params(iso: T.nilable(String)).returns(String) }
    def at(iso)
      time = iso.nil? ? nil : Time.zone.parse(iso)
      time.nil? ? "—" : time.utc.strftime("%Y-%m-%d %H:%M:%S UTC")
    end

    sig { params(started: String, finished: T.nilable(String)).returns(String) }
    def duration(started, finished)
      from = Time.zone.parse(started)
      to = finished.nil? ? Time.current : Time.zone.parse(finished)
      return "—" if from.nil? || to.nil?

      seconds = (to - from).round
      seconds < 60 ? "#{seconds}s" : "#{seconds / 60}m #{seconds % 60}s"
    end

    sig { params(expires_at: String).returns(String) }
    def time_left(expires_at)
      expiry = Time.zone.parse(expires_at)
      return "unknown expiry" if expiry.nil?

      seconds = (expiry - Time.current).round
      return "expired" unless seconds.positive?

      seconds < 60 ? "#{seconds}s left" : "#{seconds / 60}m #{seconds % 60}s left"
    end

    sig { params(hash: T.nilable(String)).returns(String) }
    def short_hash(hash)
      return "—" if hash.nil?

      algo, digest = hash.split(":", 2)
      digest.nil? ? T.must(algo)[0, 12].to_s : "#{algo}:#{digest[0, 12]}"
    end

    sig { params(status: String).returns(String) }
    def status_badge(status)
      tag.span(status.tr("_", " "), class: "badge badge-#{status}")
    end

    sig { params(status: String).returns(T::Boolean) }
    def run_active?(status)
      ::Registry::Queries::ACTIVE_STATUSES.include?(status)
    end

    sig { params(call: Fleet::Contracts::ToolCall).returns(String) }
    def call_signature(call)
      "#{call.name}(#{JSON.generate(call.arguments)})"
    end

    sig { params(record: Fleet::Registry::ToolCallRecord).returns(String) }
    def tool_call_status(record)
      record.result_status.nil? ? record.status : "#{record.status} (#{record.result_status})"
    end

    sig { params(value: T.untyped).returns(String) }
    def pretty_json(value)
      JSON.pretty_generate(value)
    end

    sig { params(detail: T::Hash[String, T.untyped]).returns(String) }
    def audit_detail(detail)
      text = JSON.generate(detail)
      text.length > DETAIL_LIMIT ? "#{text[0, DETAIL_LIMIT]}…" : text
    end

    sig { params(ref: T.nilable(String)).returns(T::Boolean) }
    def registry_blob?(ref)
      !ref.nil? && ref.start_with?(BLOB_PREFIX)
    end

    # The `type` of each trigger from agent.yaml, with the field that distinguishes it.
    sig { params(triggers: T::Array[T::Hash[String, T.untyped]]).returns(String) }
    def trigger_summary(triggers)
      return "none" if triggers.empty?

      triggers.map do |trigger|
        type = trigger["type"].to_s
        extra = trigger.values_at("mention", "cron", "event", "command").compact.first
        extra.nil? ? type : "#{type} (#{extra})"
      end.join(", ")
    end

    sig { params(quotas: Fleet::Contracts::QuotaSpec).returns(String) }
    def quota_summary(quotas)
      parts = []
      daily = quotas.daily_usd_micros
      monthly = quotas.monthly_usd_micros
      parts << "#{usd(daily)}/day" unless daily.nil?
      parts << "#{usd(monthly)}/month" unless monthly.nil?
      parts.empty? ? "none" : parts.join(", ")
    end

    sig { params(budget: Fleet::Contracts::Budget).returns(String) }
    def budget_summary(budget)
      "#{usd(budget.max_usd_micros)}, #{budget.max_turns} turns, #{budget.max_tool_calls} tool calls, " \
        "#{budget.max_wallclock_seconds}s"
    end

    sig { params(approval: Fleet::Registry::ApprovalRecord).returns(String) }
    def decision_summary(approval)
      decision = approval.decision
      return "pending" if decision.nil?

      verdict = decision.approved ? "approved" : "denied"
      note = decision.note.nil? ? "" : " — #{decision.note}"
      "#{verdict} by #{decision.approver}#{note}"
    end
  end
end
