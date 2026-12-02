# typed: strict
# frozen_string_literal: true

module Ui
  # Presentation helpers for the chargeback pages (design §13 "Chargeback"). Money is
  # integer micro-USD, formatted by FormatHelper#usd.
  module ChargebackHelper
    extend T::Sig
    include ActionView::Helpers::TagHelper

    # A cost center, or a marked "unmapped" for spend no cost center claims.
    sig { params(code: T.nilable(String)).returns(String) }
    def cost_center_label(code)
      code.nil? ? tag.span("unmapped", class: "badge badge-failed") : code
    end

    # What the report is: a closed snapshot (when, by whom) or an open preview.
    sig { params(report: Fleet::Chargeback::Report).returns(String) }
    def chargeback_status(report)
      return "Open: a preview of what closing this month would bill." unless report.status == "closed"

      "Closed #{report.closed_at} by #{report.closed_by}; this statement no longer changes."
    end

    # Whether the statements add up to the ledger rows they bill.
    sig { params(report: Fleet::Chargeback::Report).returns(String) }
    def reconciliation(report)
      return "Reconciles with the ledger to the micro-dollar." if report.reconciled?

      "Does not reconcile: statements #{report.total_usd_micros}, ledger #{report.ledger_usd_micros} micro-USD."
    end
  end
end
