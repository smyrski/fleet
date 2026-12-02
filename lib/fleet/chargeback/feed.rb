# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/chargeback/statement"

module Fleet
  module Chargeback
    # One closed statement with the id the registry gave it: ids only grow, so the id is
    # the push exporter's cursor position.
    class Entry < T::Struct
      const :id, Integer
      const :digest, String
      const :statement, Statement
    end

    # Where the push exporter reads closed statements and keeps its cursor. The Postgres
    # implementation is Registry::ActiveRecordStore::ChargebackFeed.
    module Feed
      extend T::Sig
      extend T::Helpers

      interface!

      # Runs the block with the destination's cursor (the last delivered statement id, 0 at
      # first) while holding the destination's exclusive claim, and stores the id the block
      # returns; an exception in the block leaves the cursor, and anything the block wrote,
      # where it was. False, without running the block, when another exporter holds it.
      sig do
        abstract.params(destination: String, blk: T.proc.params(last_id: Integer).returns(Integer))
                .returns(T::Boolean)
      end
      def claim(destination, &blk); end

      # The first closed statement with an id above `last_id`, or nil.
      sig { abstract.params(last_id: Integer).returns(T.nilable(Entry)) }
      def statement_after(last_id); end

      # Records that `entry` reached `destination` (a `chargeback.exported` audit event);
      # called inside the claim, so it commits with the cursor.
      sig { abstract.params(entry: Entry, destination: String).void }
      def exported(entry, destination); end
    end
  end
end
