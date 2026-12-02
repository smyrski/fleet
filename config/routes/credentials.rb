# typed: false
# frozen_string_literal: true

# Routes for the credentials component (Phase 3): the GitHub App broker that mints a run's
# installation tokens (design §10, Fleet::GithubApp).
post Fleet::GithubApp::BROKER_PATH, to: "credentials/github#create"
