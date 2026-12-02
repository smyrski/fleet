# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/mcp/run_context"
require "fleet/mcp/github/client"
require "fleet/mcp/github/scope"
require "fleet/mcp/github/shape"

module Fleet
  module MCP
    module Github
      # The write tools, with the write binding's token. The platform records an approved
      # call's result after the effect (RunContext#once); a crash between the two runs the
      # effect again, so every write here looks for its own earlier effect first:
      #
      #   comment         the comment ends with a hidden marker `<!-- fleet:<run>/<call id> -->`;
      #                   the issue's comments since the run started (less 10 minutes for clock
      #                   skew; GitHub's `since`) are searched for it first, and an existing
      #                   comment is returned instead of posting again.
      #   create_issue    the body ends with the same marker; the issues created since the run
      #                   started are searched for it first, newest first.
      #   Both read at most SEARCH_PAGES pages of 100 within that window, so only a run that
      #   saw more than 1000 comments on one issue (or issues created) could miss its own. The
      #   issue search does not filter by `creator`: the service does not know its app's bot
      #   login without another call, and the marker identifies the issue anyway.
      #   add_labels      adding a label the issue already has changes nothing (set-like).
      #   create_pr       the branch is `fleet/<run>/<call id>`: an existing pull request from
      #                   it is returned; an existing branch (a crash after the commit) is
      #                   reused, and only the pull request is opened (PullRequest).
      #   rerun_workflow  the caller names the attempt it re-runs: a run already past it is
      #                   reported and not re-run again.
      #   merge_pr        a merged pull request is reported, not merged again; `sha` guards the
      #                   head the person approved.
      #
      # Results carry numbers, ids, SHAs and urls only, never repository text.
      class Writes
        extend T::Sig

        Obj = T.type_alias { T::Hash[String, T.untyped] }

        # Pages of 100 a repeat check reads at most, within the run's own time window.
        SEARCH_PAGES = 10

        sig { params(scope: Scope).void }
        def initialize(scope)
          @scope = scope
          @args = T.let(scope.args, Obj)
        end

        sig { returns(String) }
        def comment
          text = text!("body", 16_000)
          n = number
          @scope.write do |client|
            path = "#{@scope.repo_path}/issues/#{n}/comments"
            existing = find_comment(client, path)
            if existing
              next "comment #{existing['id']} was already posted on ##{n} by this call: #{existing['html_url']}"
            end

            posted = object(client.post(path, { "body" => "#{text}\n\n#{@scope.marker}" }))
            "commented on ##{n}: #{posted['html_url']} (comment #{posted['id']})"
          end
        end

        sig { returns(String) }
        def create_issue
          title = text!("title", 256)
          labels = strings(@args["labels"])
          @scope.labels!(labels)
          body = [@args["body"].to_s.strip, @scope.marker].reject(&:empty?).join("\n\n")
          @scope.write do |client|
            existing = find_issue(client)
            next "issue ##{existing['number']} was already opened by this call: #{existing['html_url']}" if existing

            payload = { "title" => title, "body" => body }
            payload["labels"] = labels unless labels.empty?
            issue = object(client.post("#{@scope.repo_path}/issues", payload))
            "opened issue ##{issue['number']}: #{issue['html_url']}"
          end
        end

        sig { returns(String) }
        def add_labels
          labels = strings(@args["labels"])
          raise Error, "github.add_labels: labels is empty" if labels.empty?

          @scope.labels!(labels)
          n = number
          @scope.write do |client|
            now = Array(client.post("#{@scope.repo_path}/issues/#{n}/labels", { "labels" => labels }))
            "labels on ##{n}: #{Shape.labels(now)}"
          end
        end

        sig { returns(String) }
        def create_pr
          PullRequest.new(@scope).call
        end

        sig { returns(String) }
        def rerun_workflow
          id = integer!("run_id")
          attempt = integer!("attempt")
          failed_only = @args["failed_only"] != false
          @scope.write do |client|
            path = "#{@scope.repo_path}/actions/runs/#{id}"
            run = object(client.get(path))
            current = run["run_attempt"].to_i
            if current > attempt
              next "run #{id} is already at attempt #{current} (#{run['status']}); attempt #{attempt} was " \
                   "re-run before, so it is not re-run again: #{run['html_url']}"
            end
            rerunnable!(id, run, attempt)
            client.post("#{path}/#{failed_only ? 'rerun-failed-jobs' : 'rerun'}", {})
            "re-ran #{'the failed jobs of ' if failed_only}run #{id} as attempt #{current + 1}: #{run['html_url']}"
          end
        end

        sig { returns(String) }
        def merge_pr
          n = number
          method = (@args["method"] || "squash").to_s # one of merge, squash, rebase (the catalog's enum)
          @scope.write do |client|
            path = "#{@scope.repo_path}/pulls/#{n}"
            pull = object(client.get(path))
            if pull["merged"] || pull["merged_at"]
              next "pull request ##{n} is already merged as #{Shape.sha(pull['merge_commit_sha'])}; not merged again"
            end
            raise Error, "github.merge_pr: pull request ##{n} is closed" unless pull["state"] == "open"

            @scope.base!(pull.dig("base", "ref").to_s)
            payload = { "merge_method" => method }
            payload["sha"] = @args["sha"].to_s unless @args["sha"].nil?
            merged = object(client.put("#{path}/merge", payload))
            "merged ##{n} into #{pull.dig('base', 'ref')} (#{method}) as #{Shape.sha(merged['sha'])}"
          end
        end

        private

        sig { returns(Integer) }
        def number
          integer!("number")
        end

        sig { params(name: String).returns(Integer) }
        def integer!(name)
          value = @args[name]
          raise Error, "github.#{@scope.tool}: #{name} must be a positive integer" unless
            value.is_a?(Integer) && value.positive?

          value
        end

        sig { params(name: String, max: Integer).returns(String) }
        def text!(name, max)
          value = @args[name].to_s.strip
          raise Error, "github.#{@scope.tool}: #{name} is empty" if value.empty?
          raise Error, "github.#{@scope.tool}: #{name} is over #{max} characters" if value.length > max

          value
        end

        sig { params(value: T.untyped).returns(T::Array[String]) }
        def strings(value)
          Array(value).map(&:to_s).reject(&:empty?).uniq
        end

        sig { params(value: T.untyped).returns(Obj) }
        def object(value)
          raise Error, "github.#{@scope.tool}: GitHub returned #{value.class}, not an object" unless value.is_a?(Hash)

          value
        end

        # The comment this call already posted at `path`, if any: among the comments since the
        # run started (`since`), so the issue's older comments do not count against the pages.
        sig { params(client: Client, path: String).returns(T.nilable(Obj)) }
        def find_comment(client, path)
          mark = @scope.marker
          since = @scope.since
          (1..SEARCH_PAGES).each do |page|
            batch = Array(client.get(path, { "per_page" => 100, "page" => page, "since" => since })).grep(Hash)
            found = batch.find { |c| c["body"].to_s.include?(mark) }
            return found if found || batch.size < 100
          end
          nil
        end

        # The issue this call already opened, if any: the issues created since the run started,
        # newest first, stopping at the first one older than that.
        sig { params(client: Client).returns(T.nilable(Obj)) }
        def find_issue(client)
          since = @scope.since
          (1..SEARCH_PAGES).each do |page|
            batch = Array(client.get("#{@scope.repo_path}/issues",
                                     { "state" => "all", "sort" => "created", "direction" => "desc", "since" => since,
                                       "per_page" => 100, "page" => page })).grep(Hash)
            found = batch.find { |i| i["body"].to_s.include?(@scope.marker) }
            return found if found || batch.size < 100 || older?(batch.last, since)
          end
          nil
        end

        # Whether an issue was created before `since` (nothing after it on the page is newer).
        sig { params(issue: T.untyped, since: T.nilable(String)).returns(T::Boolean) }
        def older?(issue, since)
          !since.nil? && issue["created_at"].to_s < since
        end

        # Refuses to re-run an attempt that is not the run's latest or has not completed.
        sig { params(id: Integer, run: Obj, attempt: Integer).void }
        def rerunnable!(id, run, attempt)
          current = run["run_attempt"].to_i
          raise Error, "github.rerun_workflow: run #{id} is at attempt #{current}, not #{attempt}" if current < attempt
          return if run["status"] == "completed"

          raise Error, "github.rerun_workflow: run #{id} attempt #{current} is still #{run['status']}; " \
                       "only a completed run can be re-run"
        end
      end
    end
  end
end

require "fleet/mcp/github/pull_request"
