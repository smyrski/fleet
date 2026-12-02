# typed: strict
# frozen_string_literal: true

module Registry
  # A run's bearer for the platform tool service mounts (ADR-0011), by SHA-256 digest only.
  class MountToken < Row
    self.table_name = "mount_tokens"
    self.primary_key = "digest"
  end
end
