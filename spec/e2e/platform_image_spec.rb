# typed: false
# frozen_string_literal: true

require_relative "support/platform_image"

# The platform image (deploy/images/platform/Containerfile) end to end: built with
# `rake image:build`, its migrate job applied to an empty Postgres database, and the
# gateway, brain and control roles run from it with a read-only root, a tmpfs /tmp and the
# image's non-root user, against the compose Temporal and fake LLM. Opt-in with
# FLEET_E2E_IMAGE=1 (the first build takes a few minutes); see docs/e2e.md "Platform image".
RSpec.describe "Platform image end to end", :e2e do
  let(:image) { E2E::PlatformImage.current }

  # rubocop:disable RSpec/BeforeAfterAll
  before(:all) do
    skip "the platform image spec runs with FLEET_E2E_IMAGE=1" unless E2E::PlatformImage.enabled?
    E2E::PlatformImage.start!(E2E::Stack.instance)
  end

  after(:all) { E2E::PlatformImage.stop! }
  # rubocop:enable RSpec/BeforeAfterAll

  after { |example| warn "\n#{image.logs}" if example.exception && image }

  it "is one non-root image whose command picks the role, labelled and run under tini" do
    config = image.inspect_image.fetch("Config")
    expect(config["User"]).to eq("1000:1000")
    expect(config["Entrypoint"]).to eq(["/usr/bin/tini", "--"])
    expect(config["Cmd"]).to eq(%w[bin/rails server -b 0.0.0.0 -p 3000])
    expect(config["Labels"]).to include("org.opencontainers.image.title" => "fleet-platform")
    expect(config["Labels"]["org.opencontainers.image.revision"]).to match(/\A\h{40}\z/)

    E2E::PlatformImage::ROLES.each do |role|
      expect(image.inspect_container(role).dig("HostConfig", "ReadonlyRootfs")).to be(true)
      out, = image.run_in(role, "id", "-u")
      expect(out.strip).to eq("1000")
      out, status = image.run_in(role, "touch", "/app/probe")
      expect(status).not_to be_success
      expect(out).to include("Read-only file system")
      expect(image.run_in(role, "touch", "/tmp/probe").last).to be_success
    end
    out, = image.run_in("control", "kubectl", "version", "--client", "--output=json")
    expect(JSON.parse(out).dig("clientVersion", "gitVersion")).to eq("v1.37.2")
  end

  it "migrated an empty database with the migrate command" do
    migrations = Dir.glob(File.join(E2E::ROOT, "db", "migrate", "*.rb")).map { |p| File.basename(p)[/\A\d+/] }
    image.with_registry do
      applied = Registry::Run.with_connection { |c| c.select_values("SELECT version FROM schema_migrations") }
      expect(applied).to match_array(migrations)
    end
  end

  it "answers the health checks the chart probes: /healthz on the gateway and on each worker's health port" do
    gateway = Net::HTTP.get_response(URI(image.health_url("gateway")))
    expect([gateway.code, JSON.parse(gateway.body)]).to eq(["200", { "status" => "ok" }])
    %w[brain control].each do |role|
      response = Net::HTTP.get_response(URI(image.health_url(role)))
      expect(response.code).to eq("200")
      expect(JSON.parse(response.body)).to eq("status" => "ok", "worker" => "fleet-#{role}")
    end
  end

  it "runs an API-triggered agent through the image's gateway, brain, control and a local sandbox" do
    fake_llm.load("echo_then_answer")
    image.with_registry do
      E2E::Deployments.register(File.join(E2E::Helpers::AGENTS, "e2e-echo"), out_dir: image.bundle_root, store: store)
      reply = E2E::GatewayClient.new(image.gateway_url).start_run("e2e", "e2e-echo", { "text" => "from the image" })
      expect(reply.status).to eq(202)
      run_id = reply.body.fetch("run_id")

      run = wait_for_run(run_id)
      expect(run.status).to eq("succeeded")
      expect(Registry::Run.find(run_id).workflow_namespace).to eq(E2E::PlatformImage::NAMESPACE)
      expect(transcript(run_id).map(&:role)).to include("tool")
      expect(transcript(run_id)[1].content).to include("Trigger source: api", '"text": "from the image"')
      expect(costs(run_id).size).to eq(2)
    end
    expect(fake_llm.requests.first.dig("body", "tools").pluck("name")).to include("scripts__echo")
  end
end
