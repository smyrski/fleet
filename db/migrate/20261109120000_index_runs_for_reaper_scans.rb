# typed: false
# frozen_string_literal: true

# The reaper pages through active runs by (started_at, run_id) and through recently
# finished runs by (finished_at, run_id) (design §8.7). The active index is partial: the
# active runs are few, every closed run would only grow it.
class IndexRunsForReaperScans < ActiveRecord::Migration[8.1]
  def change
    add_index :runs, %i[started_at run_id],
              name: "index_runs_active_on_started_at_and_run_id",
              where: "status IN ('pending', 'running', 'waiting_human', 'waiting_approval')"
    add_index :runs, %i[finished_at run_id]
  end
end
