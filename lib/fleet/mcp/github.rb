# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/github_app/config"
require "fleet/mcp/github/server"

module Fleet
  module MCP
    # The `github` platform tool service (ADR-0011 §2, design §9.2): pull requests, issues,
    # files and workflow runs over the GitHub REST API, with installation tokens the control
    # plane's GitHub App broker mints for the run (design §10). Files:
    #
    #   github/server.rb    MCP tools from the catalog entry; per-call dispatch
    #   github/scope.rb     the call against the run's plan: pins (repo, base, labels), lease
    #   github/client.rb    the REST API over HTTPS (Net::HTTP)
    #   github/shape.rb     rows, trimming, untrusted fences, output cap
    #   github/reads.rb     get_pr, list_prs, pr_diff, list_commits, compare, get_file,
    #                       search_code, list_workflow_runs, get_check_runs, get_issue, list_issues
    #   github/writes.rb    comment, create_issue, add_labels, create_pr, rerun_workflow, merge_pr
    #   github/request.rb   the allowlisted generic request
    #
    # Configuration: the GitHub App (FLEET_GITHUB_APP_ID, FLEET_GITHUB_APP_KEY; required to
    # mount, since without the app nothing can be minted), FLEET_GITHUB_API_URL (default
    # https://api.github.com; GitHub Enterprise Server: https://<host>/api/v3) and
    # FLEET_GITHUB_MAX_BYTES (output cap, default 64KB).
    module Github
      class << self
        extend T::Sig

        sig { params(env: T::Hash[String, String]).returns(Server) }
        def from_env(env)
          config = GithubApp::Config.from_env(env)
          raise ArgumentError, "no GitHub App is configured (FLEET_GITHUB_APP_ID, FLEET_GITHUB_APP_KEY)" unless
            config.app?

          Server.new(api: config.api_url,
                     max_bytes: Integer(env.fetch("FLEET_GITHUB_MAX_BYTES", Server::DEFAULT_MAX_BYTES.to_s)))
        end
      end
    end
  end
end
