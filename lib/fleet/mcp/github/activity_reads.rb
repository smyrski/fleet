# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/mcp/github/reads"

module Fleet
  module MCP
    module Github
      # list_workflow_runs, get_check_runs, get_issue, list_issues.
      class ActivityReads < Reads
        extend T::Sig

        COMMENT_MAX = 1_500
        SUMMARY_MAX = 600
        FAILED = %w[failure timed_out action_required].freeze

        sig { returns(String) }
        def list_workflow_runs
          workflow = @args["workflow"]&.to_s
          path = workflow.nil? ? "/actions/runs" : "/actions/workflows/#{escape(workflow)}/runs"
          found = object(@scope.client.get("#{@scope.repo_path}#{path}",
                                           { "branch" => @args["branch"], "status" => @args["status"],
                                             "event" => @args["event"], "per_page" => limit(20) }))
          runs = rows(found["workflow_runs"])
          return "no workflow runs match" if runs.empty?

          Shape.table(%w[id workflow status branch event sha attempt created url], runs.map { |r| Format.run_row(r) })
        end

        sig { returns(String) }
        def get_check_runs # rubocop:disable Naming/AccessorMethodName -- the catalog's tool name
          ref = ref!("ref")
          found = object(@scope.client.get("#{@scope.repo_path}/commits/#{escape(ref)}/check-runs",
                                           { "per_page" => 100 }))
          failed, rest = rows(found["check_runs"]).partition { |c| FAILED.include?(c["conclusion"]) }
          checks = failed + rest
          return "no check runs for #{ref}" if checks.empty?

          table = Shape.table(%w[name status started completed],
                              checks.map do |c|
                                [c["name"], Format.run_state(c), c["started_at"], c["completed_at"] || "-"]
                              end)
          [table, *checks.filter_map { |c| check_output(c) }].join("\n")
        end

        sig { returns(String) }
        def get_issue # rubocop:disable Naming/AccessorMethodName -- the catalog's tool name
          client = @scope.client
          base = "#{@scope.repo_path}/issues/#{number}"
          issue = object(client.get(base))
          wanted = Integer(@args["comments"] || 10)
          out = [Format.issue_header(issue), Shape.untrusted("issue body", Shape.trim(issue["body"], BODY_MAX))]
          return out.join("\n") if wanted.zero? || issue["comments"].to_i.zero?

          rows(client.get("#{base}/comments", { "per_page" => 100 })).last(wanted).each do |c|
            out << Shape.untrusted("comment by #{Shape.login(c['user'])} at #{c['created_at']}",
                                   Shape.trim(c["body"], COMMENT_MAX))
          end
          out.join("\n")
        end

        sig { returns(String) }
        def list_issues
          labels = Array(@args["labels"]).map(&:to_s)
          issues = rows(@scope.client.get("#{@scope.repo_path}/issues",
                                          { "state" => @args["state"] || "open",
                                            "labels" => labels.empty? ? nil : labels.join(","),
                                            "since" => @args["since"], "sort" => "updated", "direction" => "desc",
                                            "per_page" => limit(30) }))
          issues = issues.reject { |i| i.key?("pull_request") }
          return "no issues match" if issues.empty?

          Shape.table(%w[number state author labels comments updated title], issues.map { |i| Format.issue_row(i) })
        end

        private

        # A check's title and summary, fenced; nil when it has neither.
        sig { params(check: Obj).returns(T.nilable(String)) }
        def check_output(check)
          summary = [check.dig("output", "title"), check.dig("output", "summary")].compact.join("\n")
          summary.empty? ? nil : Shape.untrusted("check output: #{check['name']}", Shape.trim(summary, SUMMARY_MAX))
        end
      end
    end
  end
end
