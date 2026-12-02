# typed: false
# frozen_string_literal: true

# What the workflow records about each tool call (design §8.4): the approval request that
# gated it (design §14), what kind of tool it is and which MCP server answered it, and the
# blob holding its full result when that was offloaded.
class AddCallDetailsToToolCalls < ActiveRecord::Migration[8.1]
  def change
    change_table :tool_calls, bulk: true do |t|
      t.string :approval_id
      t.string :source
      t.string :server
      t.string :result_ref
    end
  end
end
