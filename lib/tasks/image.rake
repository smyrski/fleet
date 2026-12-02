# typed: false
# frozen_string_literal: true

# Container images built with podman from the repository root (design §18,
# deploy/platform/README.md "Platform image"). IMAGE overrides the tag; VERSION overrides
# the version label and the default tag, which is otherwise the commit (with `-dirty` when
# the checkout has local changes).
namespace :image do
  git = ->(*args) { IO.popen(["git", "-C", Rails.root.to_s, *args], err: File::NULL, &:read).to_s.strip }
  version = lambda do
    ENV.fetch("VERSION") do
      short = git.call("rev-parse", "--short=12", "HEAD")
      next "dev" if short.empty?

      git.call("status", "--porcelain").empty? ? short : "#{short}-dirty"
    end
  end
  build = lambda do |containerfile, image|
    revision = git.call("rev-parse", "HEAD")
    sh "podman", "build", "--file", Rails.root.join(containerfile).to_s, "--tag", image,
       "--build-arg", "VERSION=#{version.call}",
       "--build-arg", "REVISION=#{revision.empty? ? 'unknown' : revision}",
       "--build-arg", "CREATED=#{Time.now.utc.strftime('%Y-%m-%dT%H:%M:%SZ')}",
       Rails.root.to_s
  end

  desc "Build the platform image with podman (ghcr.io/fleet/platform:<version>; IMAGE=... overrides)"
  task :build do
    build.call("deploy/images/platform/Containerfile", ENV.fetch("IMAGE") { "ghcr.io/fleet/platform:#{version.call}" })
  end

  desc "Build the sandbox base image with podman (ghcr.io/fleet/sandbox-base:<version>; IMAGE=... overrides)"
  task :sandbox do
    build.call("sandbox/images/base/Containerfile",
               ENV.fetch("IMAGE") { "ghcr.io/fleet/sandbox-base:#{version.call}" })
  end
end
