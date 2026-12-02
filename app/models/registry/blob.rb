# typed: strict
# frozen_string_literal: true

module Registry
  # Content-addressed bytes (large tool output, bundles): ref is `blob:<sha256>`.
  class Blob < Row
    self.table_name = "blobs"
    self.primary_key = "ref"
  end
end
