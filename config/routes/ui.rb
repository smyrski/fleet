# typed: false
# frozen_string_literal: true

# Web UI (design §17): runs, transcripts, approvals inbox, agent catalog, team spend, health.
# Everything lives under /ui behind Ui::Runtime.authenticator.
segment = %r{[^/]+}
scope "/ui", module: "ui", as: "ui" do
  get "/", to: "home#show", as: :root
  get "runs", to: "runs#index"
  get "runs/:run_id", to: "runs#show", as: :run, constraints: { run_id: segment }
  post "runs/:run_id/signals/:name", to: "signals#create", as: :run_signal,
                                     constraints: { run_id: segment, name: segment }
  get "runs/:run_id/blobs/:ref", to: "blobs#show", as: :run_blob, constraints: { run_id: segment, ref: segment }
  get "approvals", to: "approvals#index"
  get "approvals/:id", to: "approvals#show", as: :approval, constraints: { id: segment }
  post "approvals/:id/decision", to: "approvals#decide", as: :approval_decision, constraints: { id: segment }
  get "agents", to: "agents#index"
  get "agents/:team/:name", to: "agents#show", as: :agent, constraints: { team: segment, name: segment }
  post "agents/:team/:name/rollout/:decision", to: "rollouts#create", as: :agent_rollout,
                                               constraints: { team: segment, name: segment, decision: segment }
  get "spend", to: "spend#show"
  get "teams/:team", to: "teams#show", as: :team, constraints: { team: segment }
end
