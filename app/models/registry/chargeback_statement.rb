# typed: strict
# frozen_string_literal: true

module Registry
  # One team's immutable statement for a closed month (design §13 "Chargeback"); natural
  # key period and team. `document` is the statement as JSON, `digest` its SHA-256.
  class ChargebackStatement < Row
    self.table_name = "chargeback_statements"
  end
end
