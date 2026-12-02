# typed: strict
# frozen_string_literal: true

# `bin/dev up` and `bin/dev seed` run this inside the app (README "Run fleet locally"), with
# the FLEET_DEV_* settings and DATABASE_URL of the dev compose project.
namespace :dev do
  desc "Deploy the example agents into the local fleet's registry (bin/dev seed)"
  task seed: :environment do
    require "fleet/dev/seed"
    config = Fleet::Dev::Config.from_env(ENV.to_h, root: Rails.root.to_s)
    Fleet::Dev::Seed.new(config, store: Fleet::Registry::ActiveRecordStore.new).run
  end
end
