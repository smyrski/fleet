# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/contracts"
require "fleet/schema/agent_manifest"
require "fleet/schema/database_trigger"
require "fleet/schema/pagerduty_trigger"
require "fleet/schema/queue_trigger"
require "fleet/controller/config"
require "fleet/controller/validator/report"

module Fleet
  module Controller
    class Validator
      # Design §5.4 step 3, implemented in Ruby for Phase 1 (OPA comes with per-team limits).
      module PolicyChecks
        extend T::Sig

        HOST_PATTERN = /\A(?=.{1,253}\z)([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*\z/i
        # A `subagents.allowed` entry: an agent of the same team, or `team/name`.
        ALLOWED_AGENT = %r{\A([a-z0-9]([a-z0-9-]*[a-z0-9])?/)?[a-z0-9]([a-z0-9-]*[a-z0-9])?\z}
        MUTATING_SQL = /\b(insert|update|delete|drop|alter|truncate|create|grant|revoke|merge|call|copy|lock)\b/i

        sig { params(manifest: Schema::AgentManifest, plan: Contracts::RunPlan, report: Report).void }
        def self.run(manifest, plan, report)
          check_budget(manifest.budget, report)
          check_models(manifest.model, report)
          check_database_triggers(manifest, report)
          check_typed_triggers(manifest, report)
          check_egress(manifest.sandbox.egress, report)
          check_mutating_tools(manifest, plan, report)
          check_cli_policy(manifest.tools.cli, report)
          check_approvals(manifest, plan, report)
          check_subagents(manifest.subagents, report)
          return unless manifest.policy.flow.enforcement == "observe"

          report.warning("#/spec/policy/enforcement",
                         "information-flow policy is in observe mode; denials are only logged")
        end

        sig { params(budget: Contracts::Budget, report: Report).void }
        def self.check_budget(budget, report)
          if budget.max_usd_micros > Config::MAX_USD_MICROS
            usd = ->(micros) { Money.format_usd(micros, places: Money::MAX_DECIMALS) }
            report.error("#/spec/budget/max_usd",
                         "#{usd.call(budget.max_usd_micros)} exceeds the platform cap of #{usd.call(Config::MAX_USD_MICROS)}")
          end
          caps = { "max_turns" => [budget.max_turns, Config::MAX_TURNS],
                   "max_tool_calls" => [budget.max_tool_calls, Config::MAX_TOOL_CALLS],
                   "max_wallclock" => [budget.max_wallclock_seconds, Config::MAX_WALLCLOCK_SECONDS] }
          caps.each do |field, (value, cap)|
            next if value <= cap

            report.error("#/spec/budget/#{field}", "#{value} exceeds the platform cap of #{cap}")
          end
        end

        # Primary and fallbacks resolve through the platform model config the router uses;
        # every model they can route to must call tools (design §11.2, §11.4).
        sig { params(model: Contracts::ModelSpec, report: Report, env: T::Hash[String, T.nilable(String)]).void }
        def self.check_models(model, report, env: ENV.to_h)
          check_model_names(model, report, ModelConfig.default(env: env))
        rescue ModelConfig::Error => e
          report.error("#/spec/model", "cannot load the platform model config: #{e.message}")
        end

        sig { params(model: Contracts::ModelSpec, report: Report, models: ModelConfig).void }
        def self.check_model_names(model, report, models)
          unless Config.model_supports_tools?(model.primary, models: models)
            report.error("#/spec/model/primary", "#{model.primary} is not a tool-capable model or platform alias")
          end
          model.fallbacks.each_with_index do |fallback, i|
            next if Config.model_supports_tools?(fallback, models: models)

            report.error("#/spec/model/fallbacks/#{i}", "#{fallback} does not support tools; fallbacks must")
          end
        end

        # A database trigger query must be a single read-only statement: SELECT or WITH ... SELECT.
        sig { params(manifest: Schema::AgentManifest, report: Report).void }
        def self.check_database_triggers(manifest, report)
          manifest.triggers.each_with_index do |trigger, i|
            next unless trigger.type == "database"

            path = "#/spec/triggers/#{i}/query"
            sql = strip_sql_comments(trigger.config["query"].to_s).strip.sub(/;\s*\z/, "")
            report.error(path, "query must contain a single statement") if sql.include?(";")
            report.error(path, "query must start with SELECT or WITH") unless sql.match?(/\A(select|with)\b/i)
            if sql.match?(/\Awith\b/i) && !sql.match?(/\bselect\b/i)
              report.error(path,
                           "a WITH query must end in a SELECT")
            end
            m = sql.match(MUTATING_SQL)
            report.error(path, "query must be read-only (found #{m[1].to_s.upcase})") unless m.nil?
            report.error(path, "query must reference :cursor so polling can advance") unless sql.include?(":cursor")
            check_database_trigger_limits(trigger.config, "#/spec/triggers/#{i}", report)
          end
        end

        # The target is a credential-free Postgres URL and the interval respects the floor
        # that keeps a poller from hammering a production table (design §21). The schema has
        # already checked that both are present and that the interval is a duration.
        sig { params(config: T::Hash[String, T.untyped], path: String, report: Report).void }
        def self.check_database_trigger_limits(config, path, report)
          Schema::DatabaseTrigger.target_errors(config.fetch("target")).each do |message|
            report.error("#{path}/target", message)
          end
          floor = Schema::DatabaseTrigger::MIN_INTERVAL_SECONDS
          return if Schema::Units.duration_seconds(config.fetch("interval")) >= floor

          report.error("#{path}/interval", "interval must be at least #{floor}s")
        end

        # Triggers whose typed class checks its own fields: a queue trigger names a
        # credential-free SQS queue URL, a receive batch SQS allows, a visibility timeout
        # within SQS's range, and a dedupe key that names the message (§7.5); a pagerduty
        # trigger's filters list known event types and urgencies, without blanks or repeats
        # (§7.6).
        TYPED_TRIGGERS = T.let({ "queue" => Schema::QueueTrigger, "pagerduty" => Schema::PagerdutyTrigger }.freeze,
                               T::Hash[String, T.any(T.class_of(Schema::QueueTrigger),
                                                     T.class_of(Schema::PagerdutyTrigger))])

        sig { params(manifest: Schema::AgentManifest, report: Report).void }
        def self.check_typed_triggers(manifest, report)
          manifest.triggers.each_with_index do |trigger, i|
            typed = TYPED_TRIGGERS[trigger.type]
            next if typed.nil?

            typed.problems(trigger.config).each do |field, message|
              report.error("#/spec/triggers/#{i}/#{field}", message)
            end
          end
        end

        sig { params(sql: String).returns(String) }
        def self.strip_sql_comments(sql)
          sql.gsub(%r{/\*.*?\*/}m, " ").gsub(/--[^\n]*/, " ")
        end

        sig { params(egress: T::Array[String], report: Report).void }
        def self.check_egress(egress, report)
          egress.each_with_index do |entry, i|
            host, port, extra = entry.split(":")
            valid = extra.nil? && !host.nil? && host.match?(HOST_PATTERN) && !port.nil? &&
                    port.match?(/\A\d+\z/) && port.to_i.between?(1, 65_535)
            next if valid

            report.error("#/spec/sandbox/egress/allow/#{i}", "#{entry} is not host:port with a valid hostname and port")
          end
        end

        # Every write tool must end up requiring approval unless policy_exceptions names it.
        # Destructive tools can never be excepted.
        sig { params(manifest: Schema::AgentManifest, plan: Contracts::RunPlan, report: Report).void }
        def self.check_mutating_tools(manifest, plan, report)
          manifest.tools.mcp.each_with_index do |config, i|
            config.policy_exceptions.each do |name|
              tool = plan.tools.find { |t| t.name == "#{config.ref}__#{name}" }
              next if tool.nil? || tool.risk != Contracts::Risk::DESTRUCTIVE

              report.error("#/spec/tools/mcp/#{i}/policy_exceptions", "#{name} is destructive and cannot be excepted")
            end
          end
          plan.tools.each do |tool|
            next unless tool.source == "mcp" && tool.risk != Contracts::Risk::READ && !tool.requires_approval
            next if excepted?(manifest, tool)

            report.error("#/spec/tools/mcp", "#{tool.name} is a #{tool.risk} tool and must require approval; " \
                                             "list it under policy_exceptions to opt out")
          end
        end

        sig { params(manifest: Schema::AgentManifest, tool: Contracts::ToolSchema).returns(T::Boolean) }
        def self.excepted?(manifest, tool)
          config = manifest.tools.mcp.find { |c| c.ref == tool.server }
          !config.nil? && config.policy_exceptions.include?(tool.name.delete_prefix("#{tool.server}__"))
        end

        # The shell runs text tools only and receives no credentials (ADR-0011): an operational
        # CLI (kubectl, aws, gh, psql, ...) is a platform tool service instead.
        sig { params(cli: Schema::CliConfig, report: Report).void }
        def self.check_cli_policy(cli, report)
          cli.commands.each_with_index do |command, i|
            next if Contracts::ShellCommands::TEXT_TOOLS.include?(command)

            report.error("#/spec/tools/cli/commands/#{i}",
                         "#{command} is not a text tool; the shell runs only " \
                         "#{Contracts::ShellCommands::TEXT_TOOLS.join(', ')} and gets no credentials. Reach " \
                         "services through platform tool services (tools.mcp, design §9.2)")
          end
          policy = cli.policy
          { "allow" => policy.allow, "require_approval" => policy.require_approval, "deny" => policy.deny }
            .each do |list, patterns|
            patterns.each_with_index do |pattern, i|
              Regexp.new(pattern)
            rescue RegexpError => e
              report.error("#/spec/tools/cli/policy/#{list}/#{i}", "invalid regex: #{e.message}")
            end
          end
          return if cli.commands.empty? || !(policy.allow.empty? && policy.require_approval.empty?)

          report.error("#/spec/tools/cli/policy", "cli commands are declared but the policy allows nothing")
        end

        sig { params(manifest: Schema::AgentManifest, plan: Contracts::RunPlan, report: Report).void }
        def self.check_approvals(manifest, plan, report)
          needs = plan.tools.any?(&:requires_approval) || manifest.credentials.any?(&:require_approval) ||
                  !manifest.tools.cli.policy.require_approval.empty?
          return unless needs && manifest.approvals.approvers.empty?

          report.error("#/spec/approvals/approvers",
                       "tools or credentials require approval but no approvers are listed")
        end

        sig { params(subagents: Contracts::SubagentSpec, report: Report).void }
        def self.check_subagents(subagents, report)
          subagents.allowed.each_with_index do |name, i|
            next if name.match?(ALLOWED_AGENT)

            report.error("#/spec/subagents/allowed/#{i}", "#{name.inspect} is not an agent name or team/name")
          end
          return unless subagents.enabled && subagents.max_depth > Config::MAX_SUBAGENT_DEPTH

          report.error("#/spec/subagents/max_depth", "#{subagents.max_depth} exceeds the platform cap of " \
                                                     "#{Config::MAX_SUBAGENT_DEPTH}")
        end
      end
    end
  end
end
