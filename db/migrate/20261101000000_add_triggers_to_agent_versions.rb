# typed: false
# frozen_string_literal: true

class AddTriggersToAgentVersions < ActiveRecord::Migration[8.1]
  def change
    add_column :agent_versions, :triggers, :text, null: false, default: "[]"
  end
end
