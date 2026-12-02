# typed: strict
# frozen_string_literal: true

module Registry
  # A single-use approval token (ADR-0011), by SHA-256 digest only.
  class ApprovalToken < Row
    self.table_name = "approval_tokens"
    self.primary_key = "digest"
  end
end
