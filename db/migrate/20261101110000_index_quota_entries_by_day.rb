# typed: false
# frozen_string_literal: true

# The platform daily cap (design §13) sums every agent's quota entries since the start of
# the UTC day, so that window needs an index of its own.
class IndexQuotaEntriesByDay < ActiveRecord::Migration[8.1]
  def change
    add_index :quota_entries, :created_at
  end
end
