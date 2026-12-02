# typed: false
# frozen_string_literal: true

# An agent's runs newest first: the agent catalog reads each active agent's newest run
# (one LIMIT 1 per agent, design §17) and the agent page its recent runs, both ordered by
# (started_at, run_id) within (team, name).
class IndexRunsOnTeamNameAndStartedAt < ActiveRecord::Migration[8.1]
  def change
    add_index :runs, %i[team name started_at run_id]
  end
end
