# typed: false
# frozen_string_literal: true

# The run page's live investigation view (design §17): the run's stream as Server-Sent
# Events and the findings panel it reloads. Behind the same UI authenticator as /ui.
segment = %r{[^/]+}
scope "/ui", module: "ui", as: "ui" do
  get "runs/:run_id/stream", to: "run_streams#show", as: :run_stream, constraints: { run_id: segment }
  get "runs/:run_id/findings", to: "run_streams#findings", as: :run_findings, constraints: { run_id: segment }
end
