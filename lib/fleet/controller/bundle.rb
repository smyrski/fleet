# typed: strict
# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "minitar"
require "open3"
require "sorbet-runtime"
require "stringio"
require "time"
require "zlib"
require "fleet/contracts"
require "fleet/registry/release_records"
require "fleet/schema/agent_manifest"
require "fleet/controller/appa"
require "fleet/controller/catalog"
require "fleet/controller/resolver"
require "fleet/controller/script_introspector"

module Fleet
  module Controller
    # Builds the immutable, content-addressed bundle for one agent version (design §6):
    # the agent directory as a tar.gz plus `manifest.json` (the serialized RunPlan and
    # build metadata) and the generated `appa.toml`. The hash is taken over a canonical
    # tar of the source files alone (sorted paths, zero mtimes, fixed mode and owner), so
    # it depends only on content; the final archive is byte-identical for the same
    # inputs and `now`.
    class Bundle
      extend T::Sig

      class Result < T::Struct
        const :bundle_hash, String
        const :bundle_path, String
        const :manifest, T::Hash[String, T.untyped]
        const :appa_toml, String
      end

      MANIFEST_VERSION = 1
      SHARED_SKILLS_DIR = "skills/shared"
      EXCLUDED = [".git", "__pycache__", ".DS_Store", ".pytest_cache"].freeze
      EXCLUDED_SUFFIXES = [".pyc"].freeze
      FILE_MODE = 0o644
      DIR_MODE = 0o755

      sig do
        params(dir: String, catalog: Catalog, out_dir: String, introspector: ScriptIntrospector,
               repo_root: T.nilable(String), now: Time).returns(Result)
      end
      def self.build(dir, catalog, out_dir:, introspector: ScriptIntrospector.new, repo_root: nil, now: Time.now.utc) # rubocop:disable Metrics/ParameterLists
        new(File.expand_path(dir), catalog, introspector, repo_root).build(File.expand_path(out_dir), now)
      end

      sig { params(dir: String, catalog: Catalog, introspector: ScriptIntrospector, repo_root: T.nilable(String)).void }
      def initialize(dir, catalog, introspector, repo_root)
        @dir = dir
        @catalog = catalog
        @introspector = introspector
        @repo_root = repo_root
      end

      sig { params(out_dir: String, now: Time).returns(Result) }
      def build(out_dir, now)
        manifest = Schema::AgentManifest.load(@dir, repo_root: @repo_root)
        contents = source_files(manifest).transform_values { |abs| File.binread(abs) }
        hex = Digest::SHA256.hexdigest(tar(contents))
        bundle_hash = "sha256:#{hex}"
        plan = Resolver.resolve(manifest, @catalog, introspector: @introspector, bundle_hash: bundle_hash)
        appa = Appa.generate(plan, manifest, @catalog)
        meta = metadata(manifest, plan, contents.keys, now)

        generated = { "manifest.json" => "#{JSON.pretty_generate(meta)}\n", "appa.toml" => appa }
        FileUtils.mkdir_p(out_dir)
        bundle_path = File.join(out_dir, "#{hex}.tar.gz")
        File.binwrite(bundle_path, gzip(tar(contents.merge(generated))))
        File.write(File.join(out_dir, "#{hex}.manifest.json"), generated.fetch("manifest.json"))
        File.write(File.join(out_dir, "#{hex}.appa.toml"), appa)
        Result.new(bundle_hash: bundle_hash, bundle_path: bundle_path, manifest: meta, appa_toml: appa)
      end

      # Bundle-relative path => absolute source path, sorted. Shared skills referenced
      # from the agents repo are copied in under skills/shared/.
      sig { params(manifest: Schema::AgentManifest).returns(T::Hash[String, String]) }
      def source_files(manifest)
        files = T.let({}, T::Hash[String, String])
        Dir.glob("**/*", File::FNM_DOTMATCH, base: @dir).each do |rel|
          abs = File.join(@dir, rel)
          next unless File.file?(abs)
          next if excluded?(rel)

          files[rel] = abs
        end
        manifest.skills.select(&:shared).each do |skill|
          files[skill.path] = skill.source_path if File.file?(skill.source_path)
        end
        files.sort.to_h
      end

      sig { params(rel: String).returns(T::Boolean) }
      def excluded?(rel)
        parts = rel.split("/")
        parts.intersect?(EXCLUDED) || EXCLUDED_SUFFIXES.any? { |s| rel.end_with?(s) }
      end

      # Canonical uncompressed tar of `rel path => bytes`: entries in path order, parent
      # directories first, fixed mode, owner and mtime.
      sig { params(contents: T::Hash[String, String]).returns(String) }
      def tar(contents)
        io = StringIO.new(+"", "wb")
        Minitar::Writer.open(io) do |writer|
          dirs = T.let([], T::Array[String])
          contents.sort.each do |rel, data|
            parent_dirs(rel).each do |d|
              next if dirs.include?(d)

              dirs << d
              writer.mkdir(d, mode: DIR_MODE, mtime: 0, uid: 0, gid: 0)
            end
            writer.add_file_simple(rel, mode: FILE_MODE, mtime: 0, uid: 0, gid: 0, data: data)
          end
        end
        io.string
      end

      sig { params(rel: String).returns(T::Array[String]) }
      def parent_dirs(rel)
        parts = rel.split("/")[0...-1] || []
        parts.each_index.map { |i| T.must(parts[0..i]).join("/") }
      end

      sig { params(tar_bytes: String).returns(String) }
      def gzip(tar_bytes)
        io = StringIO.new(+"", "wb")
        gz = Zlib::GzipWriter.new(io)
        gz.mtime = 0
        gz.write(tar_bytes)
        gz.close
        io.string
      end

      sig do
        params(manifest: Schema::AgentManifest, plan: Contracts::RunPlan, sources: T::Array[String], now: Time)
          .returns(T::Hash[String, T.untyped])
      end
      def metadata(manifest, plan, sources, now)
        {
          "manifest_version" => MANIFEST_VERSION,
          "agent" => plan.agent.to_h,
          "bundle_hash" => plan.bundle_hash,
          "built_at" => now.utc.iso8601,
          "commit_sha" => commit_sha,
          "description" => manifest.description,
          "owners" => manifest.owners,
          "rollout" => Registry::RolloutSpec.from_metadata(manifest.raw.fetch("metadata")).to_h,
          "source_files" => sources,
          "plan" => plan.to_h
        }
      end

      sig { returns(T.nilable(String)) }
      def commit_sha
        out, status = Open3.capture2e("git", "-C", @dir, "rev-parse", "HEAD")
        status.success? ? out.strip : nil
      rescue SystemCallError
        nil
      end
    end
  end
end
