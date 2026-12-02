# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/mcp/github/writes"

module Fleet
  module MCP
    module Github
      # create_pr in one call: the branch `fleet/<run>/<call id>` from base, one commit of the
      # files through the Git Data API (a tree on base's tree with each file's full content,
      # or a deletion), then the pull request. Repeat-safe (Writes): an existing pull request
      # from the branch is returned, and an existing branch (a crash after the commit) is
      # reused so only the pull request is opened. Every file gets mode 100644.
      class PullRequest < Writes
        extend T::Sig

        Change = T.type_alias { [String, T.nilable(String)] }

        FILE_MODE = "100644"
        CONTENT_MAX_BYTES = 1_000_000

        sig { returns(String) }
        def call
          base = text!("base", 255)
          @scope.base!(base)
          title = text!("title", 256)
          files = changes
          @scope.write { |client| open_pr(client, base, title, files) }
        end

        private

        # The files of the call, checked: [path, content or nil for a delete].
        sig { returns(T::Array[Change]) }
        def changes
          raw = @args["files"]
          raise Error, "github.create_pr: files must be a non-empty list" unless raw.is_a?(Array) && !raw.empty?

          files = raw.map { |f| change(f) }
          dupes = files.map(&:first).tally.select { |_, n| n > 1 }.keys
          raise Error, "github.create_pr: #{dupes.join(', ')} given more than once" unless dupes.empty?

          total = files.sum { |(_, content)| content.to_s.bytesize }
          raise Error, "github.create_pr: the files are #{total} bytes, over #{CONTENT_MAX_BYTES}" if
            total > CONTENT_MAX_BYTES

          files
        end

        sig { params(file: T.untyped).returns(Change) }
        def change(file)
          raise Error, "github.create_pr: each file must be an object with a path" unless file.is_a?(Hash)

          path = file["path"].to_s
          parts = path.split("/", -1)
          if path.empty? || parts.any? { |p| p.empty? || p == "." || p == ".." } || parts.first == ".git"
            raise Error, "github.create_pr: #{path.inspect} is not a repository file path"
          end
          return [path, nil] if file["delete"] == true

          content = file["content"]
          raise Error, "github.create_pr: #{path} needs content (or delete: true)" unless content.is_a?(String)

          [path, content]
        end

        sig { params(client: Client, base: String, title: String, files: T::Array[Change]).returns(String) }
        def open_pr(client, base, title, files)
          owner, = @scope.repo
          branch = @scope.branch
          repo = @scope.repo_path
          existing = Array(client.get("#{repo}/pulls", { "head" => "#{owner}:#{branch}", "state" => "all" })).grep(Hash)
          unless existing.empty?
            pull = T.must(existing.first)
            return "pull request ##{pull['number']} was already opened by this call: #{pull['html_url']}"
          end

          head = branch_head(client, branch) || commit(client, base, branch, title, files)
          body = [@args["body"].to_s.strip, @scope.marker].reject(&:empty?).join("\n\n")
          pull = object(client.post("#{repo}/pulls", { "title" => title, "head" => branch, "base" => base,
                                                       "body" => body, "draft" => @args["draft"] == true }))
          "opened pull request ##{pull['number']}: #{pull['html_url']} (branch #{branch}, commit #{Shape.sha(head)})"
        end

        # The SHA `branch` points at, or nil when it does not exist.
        sig { params(client: Client, branch: String).returns(T.nilable(String)) }
        def branch_head(client, branch)
          object(client.get("#{@scope.repo_path}/git/ref/heads/#{branch}")).dig("object", "sha")&.to_s
        rescue Client::Failed => e
          raise unless e.status == 404

          nil
        end

        # Commits the files on top of base as one commit and points a new `branch` at it.
        sig do
          params(client: Client, base: String, branch: String, title: String, files: T::Array[Change]).returns(String)
        end
        def commit(client, base, branch, title, files)
          repo = @scope.repo_path
          parent = branch_head(client, base) || raise(Error, "github.create_pr: base branch #{base} does not exist")
          base_tree = object(client.get("#{repo}/git/commits/#{parent}")).dig("tree", "sha")
          entries = files.map do |path, content|
            entry = { "path" => path, "mode" => FILE_MODE, "type" => "blob" }
            content.nil? ? entry.merge("sha" => nil) : entry.merge("content" => content)
          end
          tree = object(client.post("#{repo}/git/trees", { "base_tree" => base_tree, "tree" => entries }))
          message = (@args["commit_message"] || title).to_s
          made = object(client.post("#{repo}/git/commits", { "message" => message, "tree" => tree["sha"],
                                                             "parents" => [parent] }))
          sha = made["sha"].to_s
          client.post("#{repo}/git/refs", { "ref" => "refs/heads/#{branch}", "sha" => sha })
          sha
        end
      end
    end
  end
end
