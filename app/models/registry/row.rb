# typed: strict
# frozen_string_literal: true

module Registry
  # Base for registry tables. Rows carry their own ISO8601 `created_at` strings (set by
  # the domain code, not by ActiveRecord), so automatic timestamping is off.
  class Row < ApplicationRecord
    self.abstract_class = true
    self.record_timestamps = false
  end
end
