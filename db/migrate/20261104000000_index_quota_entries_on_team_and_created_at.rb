# typed: false
# frozen_string_literal: true

# Team caps (design §13) sum every quota entry of a team in the current UTC day and month on
# each reservation checked against one; this index serves that range scan.
class IndexQuotaEntriesOnTeamAndCreatedAt < ActiveRecord::Migration[8.1]
  def change
    add_index :quota_entries, %i[team created_at]
  end
end
