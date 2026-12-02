# typed: false
# frozen_string_literal: true

require "open3"
require "tempfile"
require "yaml"

# Renders deploy/charts/fleet with `helm template` for the chart specs. Renders are cached
# per set of inputs: one `helm template` takes a few hundred milliseconds.
module HelmChart
  ROOT = File.expand_path("../..", __dir__)
  CHART = File.join(ROOT, "deploy/charts/fleet")
  PLATFORM_VALUES = File.join(ROOT, "deploy/platform/values.yaml")
  PRODUCTION_VALUES = File.join(CHART, "ci/production-values.yaml")
  PLATFORM_README = File.join(ROOT, "deploy/platform/README.md")
  NAMESPACE = "fleet"

  # README sections whose tables list a process's environment, and who reads it. The
  # sandbox's own table is what control hands a sandbox, not something to configure.
  README_SECTIONS = {
    "Shared environment" => ["shared"], "`fleet-control`" => ["control"], "`fleet-brain`" => ["brain"],
    "AWS identity" => %w[brain control], "`fleet-gateway`" => ["web"], "Web UI" => ["web"],
    "Platform MCP servers" => ["web"], "GitHub credential broker" => ["web"], "What the sandbox receives" => nil
  }.freeze

  # Set outside the chart: by the EKS webhooks (IRSA, Pod Identity), or static AWS keys, which
  # the README says to leave unset on EKS (they can still be added as secrets.env entries).
  INJECTED = %w[AWS_ROLE_ARN AWS_WEB_IDENTITY_TOKEN_FILE AWS_CONTAINER_CREDENTIALS_FULL_URI
                AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
                AWS_SESSION_TOKEN].freeze

  # Set by the chart from structured values, per component.
  CHART_SET = { "TEMPORAL_ADDRESS" => %w[web brain control], "TEMPORAL_NAMESPACE" => %w[web brain control],
                "FLEET_PLATFORM_VALUES" => %w[web control], "FLEET_BOOT_FILE" => %w[brain control],
                "PORT" => %w[web], "FLEET_GATEWAY_URL" => %w[control], "FLEET_HEALTH_PORT" => %w[brain control],
                "OTEL_EXPORTER_OTLP_ENDPOINT" => %w[web brain control] }.freeze

  # A failed render: helm's message.
  class RenderError < StandardError; end

  # One rendered release: every manifest, hooks included.
  class Release
    attr_reader :manifests

    def initialize(manifests)
      @manifests = manifests
    end

    def of_kind(kind)
      manifests.select { |m| m["kind"] == kind }
    end

    def find(kind, name)
      manifests.find { |m| m["kind"] == kind && m.dig("metadata", "name") == name } ||
        raise(KeyError, "no #{kind}/#{name} in the render")
    end

    def deployment(component) = find("Deployment", "fleet-#{component}")
    def env_config(component) = find("ConfigMap", "fleet-#{component}-env")["data"]
    def migration_job = find("Job", "fleet-migrations")

    # Pod templates of every workload (the Deployments and the migration Job).
    def pod_specs
      (of_kind("Deployment") + of_kind("Job")).map { |w| w.dig("spec", "template", "spec") }
    end

    def container(component)
      deployment(component).dig("spec", "template", "spec", "containers").first
    end

    # {name => secretKeyRef} of one container's env.
    def secret_refs(container)
      (container["env"] || []).filter_map do |e|
        ref = e.dig("valueFrom", "secretKeyRef")
        [e["name"], ref] if ref
      end.to_h
    end
  end

  @cache = {}

  class << self
    def available?
      return @available unless @available.nil?

      _, status = Open3.capture2e("helm", "version", "--short")
      @available = status.success?
    rescue SystemCallError
      @available = false
    end

    # `files` are values files in order; `values` is one more layer, written to a temp file
    # (no --set escaping). Raises RenderError with helm's output when the render fails.
    def render(*files, values: nil, namespace: NAMESPACE)
      key = [files, values, namespace].hash
      @cache[key] ||= Release.new(parse(template(files, values, namespace)))
    end

    def default = render(PLATFORM_VALUES)
    def production = render(PLATFORM_VALUES, PRODUCTION_VALUES)

    # {name => [reader, ...]} for every variable the README's process tables name.
    def readme_variables
      readers = nil
      File.readlines(PLATFORM_README, chomp: true).each_with_object({}) do |line, vars|
        if line.start_with?("#")
          heading = line.sub(/\A#+\s*/, "")
          readers = README_SECTIONS.find { |prefix, _| heading.start_with?(prefix) }&.last
        end
        next unless readers && line.start_with?("| `")

        line.split("|")[1].scan(/`([A-Z][A-Z0-9_]+)`/).flatten.each { |name| (vars[name] ||= []).concat(readers).uniq! }
      end
    end

    def lint(*files)
      args = ["helm", "lint", "--strict", CHART, "--namespace", NAMESPACE]
      files.each { |f| args += ["-f", f] }
      Open3.capture2e(*args)
    end

    private

    def template(files, values, namespace)
      overrides = Tempfile.new(["fleet-chart", ".yaml"])
      overrides.write((values || {}).to_yaml.delete_prefix("---").delete_prefix(" {}"))
      overrides.close
      args = ["helm", "template", "fleet", CHART, "--namespace", namespace]
      (files + [overrides.path]).each { |f| args += ["-f", f] }
      out, err, status = Open3.capture3(*args)
      raise RenderError, err unless status.success?

      out
    ensure
      overrides&.unlink
    end

    def parse(stream)
      stream.split(/^---\s*$/).filter_map { |doc| YAML.safe_load(doc) }
    end
  end
end
