# typed: strict
# frozen_string_literal: true

module Ui
  # GET /ui/runs/:run_id/blobs/:ref — the full bytes of a registry blob (large tool output,
  # design §8.3) as plain text, linked from truncated tool results in the transcript. The
  # blob is served only through a run whose transcript references it, so team visibility
  # of the run covers the blob too.
  class BlobsController < BaseController
    extend T::Sig

    sig { void }
    def show
      run = find_run(params[:run_id].to_s)
      ref = params[:ref].to_s
      referenced = queries.messages(run.run_id).any? { |m| m.content_ref == ref }
      bytes = (queries.blob(ref) if referenced) or raise NotFound, "unknown blob #{ref} for run #{run.run_id}"
      send_data bytes, type: "text/plain; charset=utf-8", disposition: "inline"
    end
  end
end
