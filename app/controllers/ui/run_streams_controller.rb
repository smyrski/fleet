# typed: strict
# frozen_string_literal: true

module Ui
  # GET /ui/runs/:run_id/stream: the run's live events as Server-Sent Events (RunStream,
  # design §17), resumable with Last-Event-ID; GET /ui/runs/:run_id/findings: the findings
  # panel the live view reloads when the agent reports new findings. Both are scoped to the
  # user's teams like the run page (another team's run is a 403 before anything streams).
  #
  # Each open stream holds a Puma thread (ActionController::Live) until it ends, at most
  # RunStream::MAX_MS; RunStream.slots caps them per process, and a request over the cap
  # gets a `retry:` hint and an immediate close, so the browser comes back a little later.
  class RunStreamsController < BaseController
    extend T::Sig
    include ActionController::Live

    BUSY_RETRY_MS = 3_000

    sig { void }
    def show
      run = find_run(params[:run_id].to_s)
      headers = response.headers
      headers["Content-Type"] = "text/event-stream"
      headers["Cache-Control"] = "no-cache"
      headers["X-Accel-Buffering"] = "no"
      headers["Last-Modified"] = Time.now.httpdate # keeps Rack::ETag from buffering the body
      stream(run.run_id)
    end

    sig { void }
    def findings
      run = find_run(params[:run_id].to_s)
      render partial: "ui/runs/findings", layout: false,
             locals: { run: run, versions: queries.store.streams.findings(run.run_id) }
    end

    private

    sig { params(run_id: String).void }
    def stream(run_id)
      slots = RunStream.slots
      unless slots.acquire
        response.stream.write("retry: #{BUSY_RETRY_MS}\n: busy\n\n")
        return
      end

      begin
        after = RunStream.cursor(request.headers["Last-Event-ID"] || params[:after])
        RunStream.new(store: queries.store, run_id: run_id, after: after).run { |chunk| response.stream.write(chunk) }
      ensure
        slots.release
      end
    rescue ActionController::Live::ClientDisconnected, IOError
      nil # the browser went away; it resumes from its Last-Event-ID
    ensure
      response.stream.close
    end
  end
end
