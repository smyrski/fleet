# typed: strict
# frozen_string_literal: true

module Registry
  # One version of a run's findings (report_findings, design §9.5); `findings` is JSON.
  class Finding < Row
    self.table_name = "run_findings"
  end
end
