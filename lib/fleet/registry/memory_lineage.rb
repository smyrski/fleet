# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/registry/records"

module Fleet
  module Registry
    # Run lineage over the MemoryStore's runs (design §12): a run's children and its whole
    # subtree, as the ActiveRecord store's recursive query computes them. The caller holds
    # the store's mutex.
    module MemoryLineage
      extend T::Sig

      sig { params(runs: T::Hash[String, RunRecord], run_id: String).returns(T::Array[RunRecord]) }
      def self.children(runs, run_id) = runs.values.select { |r| r.lineage.parent_run_id == run_id }

      # The run and every descendant's id.
      sig { params(runs: T::Hash[String, RunRecord], run_id: String).returns(T::Set[String]) }
      def self.subtree_ids(runs, run_id)
        ids = Set[run_id]
        frontier = T.let([run_id], T::Array[String])
        until frontier.empty?
          frontier = frontier.flat_map { |id| children(runs, id).map(&:run_id) } - ids.to_a
          ids.merge(frontier)
        end
        ids
      end
    end
  end
end
