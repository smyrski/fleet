# typed: strict
# frozen_string_literal: true

require "base64"
require "uri"
require "sorbet-runtime"
require "fleet/mcp/github/reads"

module Fleet
  module MCP
    module Github
      # list_commits, compare, get_file, search_code.
      class RepoReads < Reads
        extend T::Sig

        FILE_MAX_BYTES = 100_000
        COMPARE_COMMITS = 50
        COMPARE_FILES = 100
        TEXT_MATCH = "application/vnd.github.text-match+json"
        # Search qualifiers that would reach past the call's repository.
        FOREIGN = /(?:\A|\s)-?(?:repo|org|user|owner|enterprise|is):/i

        sig { returns(String) }
        def list_commits
          commits = rows(@scope.client.get("#{@scope.repo_path}/commits",
                                           { "sha" => @args["ref"], "path" => @args["path"], "since" => @args["since"],
                                             "until" => @args["until"], "per_page" => limit(30) }))
          return "no commits match" if commits.empty?

          Shape.table(%w[sha date author message], commits.map { |c| Format.commit_row(c) })
        end

        sig { returns(String) }
        def compare
          base = ref!("base")
          head = ref!("head")
          cmp = object(@scope.client.get("#{@scope.repo_path}/compare/#{escape(base)}...#{escape(head)}"))
          commits = rows(cmp["commits"])
          files = rows(cmp["files"])
          lines = ["#{base}...#{head}: #{cmp['status']}, #{cmp['ahead_by']} ahead, #{cmp['behind_by']} behind, " \
                   "#{cmp['total_commits']} commits, #{files.size} files"]
          lines.concat(commit_lines(commits), file_lines(files)).join("\n")
        end

        sig { returns(String) }
        def get_file # rubocop:disable Naming/AccessorMethodName -- the catalog's tool name
          path = @args["path"].to_s.delete_prefix("/").delete_suffix("/")
          raise Error, "github.get_file: path must not contain .." if path.split("/").include?("..")

          encoded = path.split("/").map { |part| URI.encode_www_form_component(part).gsub("+", "%20") }.join("/")
          found = @scope.client.get("#{@scope.repo_path}/contents/#{encoded}", { "ref" => @args["ref"] })
          return Format.directory(path, found) if found.is_a?(Array)

          file_content(path, object(found))
        end

        sig { returns(String) }
        def search_code
          query = @args["query"].to_s.strip
          raise Error, "github.search_code: query is empty" if query.empty?
          if FOREIGN.match?(query)
            raise RunContext::Refused, "github.search_code: the query may not name repo, org, user, owner, " \
                                       "enterprise or is qualifiers; the platform adds the repository"
          end

          owner, name = @scope.repo
          found = object(@scope.client.get("/search/code", { "q" => "#{query} repo:#{owner}/#{name}",
                                                             "per_page" => limit(20, 50) }, accept: TEXT_MATCH))
          items = rows(found["items"])
          return "no code matches #{query}" if items.empty?

          ["#{found['total_count']} results (showing #{items.size})", *items.map do |i|
            Format.search_hit(i)
          end].join("\n")
        end

        private

        sig { params(commits: T::Array[Obj]).returns(T::Array[String]) }
        def commit_lines(commits)
          out = [Shape.table(%w[sha date author message], commits.last(COMPARE_COMMITS).map do |c|
            Format.commit_row(c)
          end)]
          out << "(showing the last #{COMPARE_COMMITS} of #{commits.size} commits)" if commits.size > COMPARE_COMMITS
          out
        end

        sig { params(files: T::Array[Obj]).returns(T::Array[String]) }
        def file_lines(files)
          return [] if files.empty?

          out = [Shape.table(%w[status +/- file], files.first(COMPARE_FILES).map { |f| Format.file_row(f) })]
          out << "(showing #{COMPARE_FILES} of #{files.size} files)" if files.size > COMPARE_FILES
          out
        end

        sig { params(path: String, file: Obj).returns(String) }
        def file_content(path, file)
          raise Error, "github.get_file: #{path} is a #{file['type']}, not a file or directory" unless
            file["type"] == "file"

          size = file["size"].to_i
          if size > FILE_MAX_BYTES
            raise Error, "github.get_file: #{path} is #{size} bytes, over the #{FILE_MAX_BYTES}-byte limit; " \
                         "use pr_diff or search_code for the part you need"
          end
          text = Base64.decode64(file["content"].to_s).force_encoding(Encoding::UTF_8)
          if text.include?("\0") || !text.valid_encoding?
            raise Error, "github.get_file: #{path} is a binary file; only text files are returned"
          end

          "#{path} at #{@args['ref'] || 'default branch'} (#{size} bytes, blob #{Shape.sha(file['sha'])})\n" \
            "#{Shape.untrusted("file #{path}", text)}"
        end
      end
    end
  end
end
