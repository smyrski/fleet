# The end-to-end environment (docs/e2e.md): the test settings, but on Postgres (the
# production engine) from DATABASE_URL, eager loaded like production, and logging to
# log/e2e.log. The Rails server, the brain worker, and the control worker all boot it.
require_relative "test"

Rails.application.configure do
  # A real server process, not a request spec: keep exceptions out of response bodies.
  config.consider_all_requests_local = false

  # The e2e harness runs migrations against Postgres; db/schema.rb stays the SQLite dump.
  config.active_record.dump_schema_after_migration = false

  # Not a Rails.env.local? environment, so Rails will not generate a dev secret by itself.
  config.secret_key_base = ENV.fetch("SECRET_KEY_BASE", "e2e-only-not-a-secret-" * 4)

  config.log_level = ENV.fetch("RAILS_LOG_LEVEL", "info").to_sym
end
