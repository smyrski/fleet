# typed: false
# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require "fleet/gateway/config"

RSpec.describe Fleet::Gateway::Config do
  it "applies defaults when the environment is empty or blank" do
    config = described_class.from_env({ "PORT" => " ", "DATABASE_URL" => "" })
    expect(config.port).to eq(8080)
    expect(config.database_url).to be_nil
    expect(config.temporal_address).to eq("localhost:7233")
    expect(config.temporal_namespace).to eq("default")
    expect(config.task_queue).to eq("brain")
    expect(config.webhook_secrets).to eq({})
    expect(config.bundle_root).to eq("bundles")
    expect(config.rate_limit_per_minute).to eq(60)
    expect(config.max_parallel).to eq(10)
    expect(config.platform_daily_usd_micros).to be_nil
    expect(config.trigger_dedupe_hours).to eq(168)
    expect(config.team_caps.serialize).to eq("teams" => {}) # deploy/platform/values.yaml caps no team
  end

  it "reads every variable" do
    env = { "PORT" => "9000", "DATABASE_URL" => "postgres://x", "TEMPORAL_ADDRESS" => "t:7233",
            "TEMPORAL_NAMESPACE" => "fleet", "FLEET_TASK_QUEUE" => "q", "FLEET_WEBHOOK_SECRETS" => '{"api":"s"}',
            "FLEET_BUNDLE_ROOT" => "/b", "FLEET_RATE_LIMIT_PER_MINUTE" => "5", "FLEET_MAX_PARALLEL" => "3",
            "FLEET_PLATFORM_DAILY_USD" => "250.5", "FLEET_TRIGGER_DEDUPE_HOURS" => "24" }
    config = described_class.from_env(env, values_path: "/nonexistent/values.yaml")
    expect(config.to_h).to eq(
      "port" => 9000, "database_url" => "postgres://x", "temporal_address" => "t:7233",
      "temporal_namespace" => "fleet", "task_queue" => "q", "webhook_secrets" => { "api" => "s" },
      "bundle_root" => "/b", "rate_limit_per_minute" => 5, "max_parallel" => 3,
      "platform_daily_usd_micros" => 250_500_000, "trigger_dedupe_hours" => 24,
      "team_caps" => { "teams" => {} }, "cost_centers" => { "teams" => {}, "agents" => {} }
    )
  end

  it "rejects non-positive or non-numeric integers" do
    expect { described_class.from_env({ "PORT" => "abc" }) }.to raise_error(ArgumentError, /PORT/)
    expect { described_class.from_env({ "FLEET_MAX_PARALLEL" => "0" }) }
      .to raise_error(ArgumentError, /FLEET_MAX_PARALLEL/)
  end

  it "reads the platform daily cap exactly as integer micro-USD" do
    cap = ->(value) { described_class.from_env({ "FLEET_PLATFORM_DAILY_USD" => value }).platform_daily_usd_micros }
    expect(cap.call("100")).to be_an(Integer).and eq(100_000_000)
    expect(cap.call("1.005")).to eq(1_005_000) # Float("1.005") * 1e6 would be 1_004_999.9999999999
    expect(cap.call("0.000001")).to eq(1)
    expect { cap.call("-1") }.to raise_error(ArgumentError, /FLEET_PLATFORM_DAILY_USD must be a non-negative/)
    expect { cap.call("1e3") }.to raise_error(ArgumentError, /FLEET_PLATFORM_DAILY_USD must be a non-negative/)
    expect { cap.call("0.0000001") }
      .to raise_error(ArgumentError, /FLEET_PLATFORM_DAILY_USD: 0.0000001 has more than 6 decimal places/)
  end

  it "rejects malformed secrets without echoing them" do
    expect { described_class.from_env({ "FLEET_WEBHOOK_SECRETS" => "{topsecret" }) }
      .to raise_error(ArgumentError) { |e| expect(e.message).not_to include("topsecret") }
    expect { described_class.from_env({ "FLEET_WEBHOOK_SECRETS" => '["topsecret"]' }) }
      .to raise_error(ArgumentError) { |e| expect(e.message).not_to include("topsecret") }
    expect { described_class.from_env({ "FLEET_WEBHOOK_SECRETS" => '{"api": 1}' }) }
      .to raise_error(ArgumentError, /object of strings/)
  end

  it "redacts secrets from inspect" do
    config = described_class.from_env({ "FLEET_WEBHOOK_SECRETS" => '{"api":"topsecret"}' })
    expect(config.inspect).to include("api")
    expect(config.inspect).to include("[REDACTED]")
    expect(config.inspect).not_to include("topsecret")
  end

  describe "team caps from the platform values file" do
    let(:dir) { Dir.mktmpdir }
    let(:path) { File.join(dir, "values.yaml") }

    after { FileUtils.rm_rf(dir) }

    define_method(:caps) do |yaml|
      File.write(path, yaml)
      described_class.from_env({}, values_path: path).team_caps
    end

    it "parses each team's caps exactly into micro-USD, with the default for unlisted teams" do
      parsed = caps(<<~YAML)
        sandbox: { image: x }
        teams:
          payments: { daily_usd: 200.5, monthly_usd: "4000.000001" }
          search: { daily_usd: 1.005, critical_bypass: false }
          lab: {}
          open:
        teams_default: { monthly_usd: 100 }
      YAML
      expect(parsed.for("payments").serialize)
        .to eq("daily_usd_micros" => 200_500_000, "monthly_usd_micros" => 4_000_000_001, "critical_bypass" => true)
      expect(parsed.for("search").serialize).to eq("daily_usd_micros" => 1_005_000, "critical_bypass" => false)
      expect(parsed.for("lab").serialize).to eq("critical_bypass" => true) # listed without caps: uncapped
      expect(parsed.for("open").serialize).to eq("critical_bypass" => true)
      expect(parsed.for("infra").serialize).to eq("monthly_usd_micros" => 100_000_000, "critical_bypass" => true)
      expect(caps("teams:\n  payments: { daily_usd: 1 }\n").for("infra")).to be_nil
    end

    it "reads cost centers beside the caps, and an entry with only a cost center keeps the default caps" do
      File.write(path, <<~YAML)
        teams:
          payments: { daily_usd: 2, cost_center: CC-1, agents: { fraud: { cost_center: CC-2 } } }
          billing: { cost_center: CC-3 }
          lab: {}
        teams_default: { daily_usd: 9 }
      YAML
      config = described_class.from_env({}, values_path: path)
      expect(config.cost_centers.serialize).to eq("teams" => { "payments" => "CC-1", "billing" => "CC-3" },
                                                  "agents" => { "payments/fraud" => "CC-2" })
      expect(config.team_caps.for("payments")&.daily_usd_micros).to eq(2_000_000)
      expect(config.team_caps.for("billing")&.daily_usd_micros).to eq(9_000_000)
      expect(config.team_caps.for("lab")&.daily_usd_micros).to be_nil
      expect { caps("teams_default: { cost_center: CC-1 }\n") }
        .to raise_error(ArgumentError,
                        /teams_default: unknown key "cost_center" \(allowed: daily_usd, monthly_usd, critical_bypass\)/)
    end

    it "reads FLEET_PLATFORM_VALUES and treats a missing or empty file as no team caps" do
      File.write(path, "teams:\n  payments: { daily_usd: 3 }\n")
      config = described_class.from_env({ "FLEET_PLATFORM_VALUES" => path })
      expect(config.team_caps.for("payments")&.daily_usd_micros).to eq(3_000_000)
      expect(described_class.from_env({}, values_path: File.join(dir, "missing.yaml")).team_caps.teams).to eq({})
      expect(caps("").teams).to eq({})
      expect(caps("teams:\n").teams).to eq({})
    end

    it "fails with the file and key path for any malformed value" do
      {
        "teams:\n  payments: { daily_usd: -1 }\n" => 'teams.payments.daily_usd: "-1" is not a non-negative',
        "teams:\n  payments: { monthly_usd: 0.0000001 }\n" => "teams.payments.monthly_usd: 1.0e-07 has more than 6",
        "teams:\n  payments: { daily_usd: '1.2345678' }\n" => "teams.payments.daily_usd: 1.2345678 has more than 6",
        "teams:\n  payments: { daily_usd: true }\n" => "teams.payments.daily_usd: must be a number",
        "teams:\n  payments: { critical_bypass: 'no' }\n" => "teams.payments.critical_bypass must be true or false",
        "teams:\n  payments: { daily: 5 }\n" => 'teams.payments: unknown key "daily"',
        "teams:\n  payments: 5\n" => "teams.payments must be a mapping",
        "teams:\n  Payments: {}\n" => 'teams: "Payments" is not a team name',
        "teams:\n  42: {}\n" => "teams: 42 is not a team name",
        "teams: [payments]\n" => "teams must be a mapping",
        "teams_default: { daily_usd: x }\n" => 'teams_default.daily_usd: "x" is not a non-negative',
        "- a list\n" => "must be a YAML mapping",
        "teams: {\n" => "not valid YAML"
      }.each do |yaml, message|
        expect { caps(yaml) }
          .to raise_error(ArgumentError) { |e| expect(e.message).to start_with("#{path}: #{message}") }
      end
    end
  end
end
