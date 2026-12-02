# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/mcp/github/shape"

module Fleet
  module MCP
    module Github
      # How the read tools print GitHub's objects: one-line rows and short headers. Free text
      # written by people (patches, search fragments) is fenced as untrusted (Shape.untrusted).
      module Format
        extend T::Sig

        Obj = T.type_alias { T::Hash[String, T.untyped] }

        sig { params(pull: Obj).returns(String) }
        def self.pr_state(pull)
          return "merged" if pull["merged_at"] || pull["merged"]
          return "draft" if pull["draft"] && pull["state"] == "open"

          pull["state"].to_s
        end

        sig { params(pull: Obj).returns(T::Array[T.untyped]) }
        def self.pr_row(pull)
          ["##{pull['number']}", pr_state(pull), Shape.login(pull["user"]),
           "#{pull.dig('base', 'ref')}<-#{pull.dig('head', 'ref')}", pull["updated_at"],
           Shape.labels(pull["labels"]), Shape.line(pull["title"])]
        end

        sig { params(pull: Obj).returns(String) }
        def self.pr_header(pull)
          mergeable = pull["mergeable"].nil? ? "unknown" : pull["mergeable"]
          ["##{pull['number']} #{Shape.line(pull['title'], 200)}",
           "state: #{pr_state(pull)}; author: #{Shape.login(pull['user'])}; " \
           "#{ref(pull['base'])} <- #{ref(pull['head'])}",
           "mergeable: #{mergeable} (#{pull['mergeable_state'] || '-'}); " \
           "labels: #{Shape.labels(pull['labels'])}; requested reviewers: #{reviewers(pull)}",
           "+#{pull['additions']} -#{pull['deletions']} in #{pull['changed_files']} files, " \
           "#{pull['commits']} commits; created #{pull['created_at']}, updated #{pull['updated_at']}#{merged(pull)}",
           "url: #{pull['html_url']}"].join("\n")
        end

        # Each reviewer's latest review state.
        sig { params(reviews: T::Array[Obj]).returns(String) }
        def self.review_line(reviews)
          latest = reviews.to_h { |r| [Shape.login(r["user"]), r["state"]] }
          "reviews: #{latest.empty? ? '-' : latest.map { |who, state| "#{who} #{state}" }.join(', ')}"
        end

        # One changed file with its patch cut to `max` bytes.
        sig { params(file: Obj, max: Integer).returns(String) }
        def self.file_patch(file, max)
          head = "#{file['status']} #{file['filename']} (+#{file['additions']} -#{file['deletions']})"
          head += " from #{file['previous_filename']}" if file["previous_filename"]
          patch = file["patch"]
          return "#{head}\n(no patch: binary, too large or unchanged content)" if patch.nil?

          text = T.let(patch.to_s, String)
          if text.bytesize > max
            text = "#{T.must(text.byteslice(0, max)).scrub('')}\n[patch truncated: #{text.bytesize} bytes]"
          end
          "#{head}\n#{Shape.untrusted("patch #{file['filename']}", text)}"
        end

        sig { params(commit: Obj).returns(T::Array[T.untyped]) }
        def self.commit_row(commit)
          author = commit.dig("author", "login") || commit.dig("commit", "author", "name") || "-"
          [Shape.sha(commit["sha"]), commit.dig("commit", "author", "date"), author,
           Shape.line(commit.dig("commit", "message"))]
        end

        sig { params(file: Obj).returns(T::Array[T.untyped]) }
        def self.file_row(file)
          [file["status"], "+#{file['additions']}/-#{file['deletions']}", file["filename"]]
        end

        sig { params(path: String, entries: T::Array[T.untyped]).returns(String) }
        def self.directory(path, entries)
          rows = entries.grep(Hash).map { |e| [e["type"], e["size"], e["name"]] }
          "#{path}/ (#{rows.size} entries)\n#{Shape.table(%w[type size name], rows)}"
        end

        sig { params(item: Obj).returns(String) }
        def self.search_hit(item)
          fragments = Array(item["text_matches"]).grep(Hash).map { |m| Shape.trim(m["fragment"], 400) }
          return item["path"].to_s if fragments.empty?

          "#{item['path']}\n#{Shape.untrusted("match in #{item['path']}", fragments.join("\n...\n"))}"
        end

        # A workflow or check run's status, with its conclusion once it has one.
        sig { params(run: Obj).returns(String) }
        def self.run_state(run)
          conclusion = run["conclusion"]
          conclusion.nil? ? run["status"].to_s : "#{run['status']}/#{conclusion}"
        end

        sig { params(run: Obj).returns(T::Array[T.untyped]) }
        def self.run_row(run)
          [run["id"], run["name"], run_state(run), run["head_branch"], run["event"], Shape.sha(run["head_sha"]),
           run["run_attempt"], run["created_at"], run["html_url"]]
        end

        sig { params(issue: Obj).returns(T::Array[T.untyped]) }
        def self.issue_row(issue)
          ["##{issue['number']}", issue["state"], Shape.login(issue["user"]), Shape.labels(issue["labels"]),
           issue["comments"], issue["updated_at"], Shape.line(issue["title"])]
        end

        sig { params(issue: Obj).returns(String) }
        def self.issue_header(issue)
          kind = issue.key?("pull_request") ? "pull request" : "issue"
          reason = issue["state_reason"] ? " (#{issue['state_reason']})" : ""
          assignees = Array(issue["assignees"]).map { |u| Shape.login(u) }
          ["##{issue['number']} #{Shape.line(issue['title'], 200)}",
           "#{kind}; state: #{issue['state']}#{reason}; author: #{Shape.login(issue['user'])}; " \
           "labels: #{Shape.labels(issue['labels'])}; assignees: #{assignees.empty? ? '-' : assignees.join(',')}",
           "comments: #{issue['comments']}; created #{issue['created_at']}, updated #{issue['updated_at']}",
           "url: #{issue['html_url']}"].join("\n")
        end

        sig { params(side: T.untyped).returns(String) }
        def self.ref(side)
          side.is_a?(Hash) ? "#{side['ref']} (#{Shape.sha(side['sha'])})" : "-"
        end

        sig { params(pull: Obj).returns(String) }
        def self.reviewers(pull)
          names = Array(pull["requested_reviewers"]).map { |u| Shape.login(u) } +
                  Array(pull["requested_teams"]).grep(Hash).map { |t| "team:#{t['slug']}" }
          names.empty? ? "-" : names.join(",")
        end

        sig { params(pull: Obj).returns(String) }
        def self.merged(pull)
          at = pull["merged_at"]
          at ? ", merged #{at} as #{Shape.sha(pull['merge_commit_sha'])}" : ""
        end

        private_class_method :ref, :reviewers, :merged
      end
    end
  end
end
