# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/mcp/github/reads"

module Fleet
  module MCP
    module Github
      # get_pr, list_prs, pr_diff.
      class PullReads < Reads
        extend T::Sig

        PATCH_MAX_BYTES = 8_192
        DIFF_MAX_BYTES = 200_000
        DIFF_FILES = 300

        sig { returns(String) }
        def get_pr # rubocop:disable Naming/AccessorMethodName -- the catalog's tool name
          client = @scope.client
          base = "#{@scope.repo_path}/pulls/#{number}"
          pull = object(client.get(base))
          reviews = rows(client.get("#{base}/reviews", { "per_page" => 100 }))
          [Format.pr_header(pull), Format.review_line(reviews),
           Shape.untrusted("pull request description", Shape.trim(pull["body"], BODY_MAX))].join("\n")
        end

        sig { returns(String) }
        def list_prs
          pulls = rows(@scope.client.get("#{@scope.repo_path}/pulls",
                                         { "state" => @args["state"] || "open", "base" => @args["base"],
                                           "head" => @args["head"], "sort" => "updated", "direction" => "desc",
                                           "per_page" => limit(30) }))
          return "no pull requests match" if pulls.empty?

          Shape.table(%w[number state author base<-head updated labels title], pulls.map { |p| Format.pr_row(p) })
        end

        sig { returns(String) }
        def pr_diff
          files = changed_files
          path = @args["path"]&.to_s
          files = files.select { |f| f["filename"] == path } unless path.nil?
          return "no changed file #{path} in pull request ##{number}" if files.empty?

          max = Integer(@args["max_file_bytes"] || PATCH_MAX_BYTES)
          out = ["#{files.size} files changed in ##{number}"]
          files.each { |f| out << Format.file_patch(f, max) }
          Shape.cap(out.join("\n\n"), DIFF_MAX_BYTES)
        end

        private

        # The pull request's files, up to DIFF_FILES (GitHub lists at most 3000).
        sig { returns(T::Array[Obj]) }
        def changed_files
          client = @scope.client
          files = T.let([], T::Array[Obj])
          page = 1
          loop do
            batch = rows(client.get("#{@scope.repo_path}/pulls/#{number}/files", { "per_page" => 100, "page" => page }))
            files.concat(batch)
            break if batch.size < 100 || files.size >= DIFF_FILES

            page += 1
          end
          files.first(DIFF_FILES)
        end
      end
    end
  end
end
