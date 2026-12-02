# typed: false
# frozen_string_literal: true

require "yaml"

module E2E
  # The platform values file the stack's processes read (FLEET_PLATFORM_VALUES):
  # deploy/platform/values.yaml plus the e2e team caps (design §13), written to
  # <work_dir>/platform_values.yaml before the processes start. Mixed into Stack; it reads
  # Stack's @root and @work_dir.
  module PlatformValues
    # Only spec/e2e/team_quotas_spec.rb deploys agents in the capped teams, so no other spec
    # is capped by them.
    TEAMS = {
      "e2e-teamcap" => { "daily_usd" => 2.5, "monthly_usd" => 1000 },
      "e2e-teamstrict" => { "daily_usd" => 0.5, "critical_bypass" => false },
      # spec/e2e/chargeback_spec.rb: a cost center for one team (no caps); e2e-cb-beta has none,
      # so its spend shows as unmapped.
      "e2e-cb-alpha" => { "cost_center" => "CC-ALPHA" }
    }.freeze

    def platform_values_path = File.join(@work_dir, "platform_values.yaml")

    def platform_values_env = { "FLEET_PLATFORM_VALUES" => platform_values_path }

    def write_platform_values
      values = YAML.safe_load_file(File.join(@root, "deploy", "platform", "values.yaml"))
      File.write(platform_values_path, YAML.dump(values.merge("teams" => TEAMS.transform_values(&:dup))))
    end
  end
end
