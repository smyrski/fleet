# typed: false
# frozen_string_literal: true

require "json"
require "open3"
require "socket"

module E2E
  # The sandbox image under the pod's restrictions, and an HTTP endpoint on the host that
  # stands in for the gateway. Used by spec/e2e/shell_network_spec.rb only.
  module ShellNetwork
    IMAGE = "localhost/fleet/sandbox-base:e2e-shellnet"
    BODY = "fleet-gateway-ok"
    RESTRICTIONS = ["--user", "1000:1000", "--cap-drop=ALL", "--read-only", "--tmpfs", "/tmp:rw,size=64m,mode=1777",
                    "--security-opt", "no-new-privileges"].freeze

    class << self
      def enabled? = ENV["FLEET_E2E_SANDBOX_IMAGE"] == "1"

      def start!
        build!
        # macOS: podman's VM reaches the host's loopback as host.containers.internal.
        @server = TCPServer.new(RUBY_PLATFORM.include?("darwin") ? "127.0.0.1" : "0.0.0.0", 0)
        @thread = Thread.new { loop { answer(@server.accept) } }
      end

      def stop!
        @thread&.kill
        @server&.close
        system("podman", "rmi", "--force", IMAGE, out: File::NULL, err: File::NULL)
      end

      def url = "http://host.containers.internal:#{@server.addr[1]}/healthz"

      def run(script)
        Open3.capture3("podman", "run", "--rm", *RESTRICTIONS, "--env", "BUNDLE_GEMFILE=/app/Gemfile",
                       "--entrypoint", "ruby", IMAGE, "-rbundler/setup", "-I/app/lib", "-e", script)
      end

      private

      def build!
        out, status = Open3.capture2e("podman", "build", "--file",
                                      File.join(ROOT, "sandbox/images/base/Containerfile"), "--tag", IMAGE, ROOT)
        raise "podman build failed:\n#{out.lines.last(30).join}" unless status.success?
      end

      def answer(client)
        client.gets
        client.write("HTTP/1.1 200 OK\r\nContent-Length: #{BODY.bytesize}\r\nConnection: close\r\n\r\n#{BODY}")
        client.close
      end
    end
  end
end

# The shell has no network (ADR-0011, design §9.3), in the sandbox image under the pod's
# restrictions: the image is built from sandbox/images/base/Containerfile and run by podman as
# its non-root user, with every capability dropped, a read-only root, a tmpfs /tmp and
# no-new-privileges. Inside it a Fleet::Sandbox::Shell in `isolated` mode (what the control
# plane sets for kubernetes sandboxes) runs `curl` against an HTTP endpoint on the host
# standing in for the gateway, and the worker process itself fetches the same URL. The curl
# must fail and the worker's fetch must succeed; the same command in `host` mode reaching it
# shows the failure is the namespace's. Opt-in with FLEET_E2E_SANDBOX_IMAGE=1 (the build takes
# a few minutes); it does not use the shared stack. The image tag is this spec's own and is
# removed afterwards.
RSpec.describe "Shell network namespace in the sandbox image", :e2e, stack: false do
  # rubocop:disable RSpec/BeforeAfterAll
  before(:all) do
    skip "the sandbox image spec runs with FLEET_E2E_SANDBOX_IMAGE=1" unless E2E::ShellNetwork.enabled?
    E2E::ShellNetwork.start!
  end

  after(:all) { E2E::ShellNetwork.stop! if E2E::ShellNetwork.enabled? }
  # rubocop:enable RSpec/BeforeAfterAll

  let(:url) { E2E::ShellNetwork.url }
  let(:script) do
    <<~RUBY
      require "json"
      require "net/http"
      require "fleet/contracts"
      require "fleet/sandbox/shell"
      policy = Fleet::Contracts::CliPolicy.new(allow: [".*"])
      result = { "uid" => Process.uid }
      %w[isolated host].each do |network|
        shell = Fleet::Sandbox::Shell.new(policy: policy, scratch_dir: "/tmp/fleet/shell-\#{network}", network: network)
        run = shell.run("curl -sS -m 5 #{url}; echo; cat /proc/net/dev", timeout: 20)
        result[network] = { "exit" => run.exit_code, "stdout" => run.stdout, "stderr" => run.stderr }
      end
      result["worker"] = Net::HTTP.get(URI(#{url.inspect}))
      puts JSON.generate(result)
    RUBY
  end

  it "gives each shell command a network namespace with no route out, while the worker reaches the gateway" do
    out, err, status = E2E::ShellNetwork.run(script)
    expect(status).to be_success, "#{out}\n#{err}"
    result = JSON.parse(out.lines.last)
    expect(result["uid"]).to eq(1000)

    isolated = result.fetch("isolated")
    expect(isolated["stdout"]).not_to include(E2E::ShellNetwork::BODY)
    expect(isolated["stderr"]).to match(/curl: \(\d+\)/)
    expect(isolated["stdout"].scan(/^\s*(\w+):/).flatten).to eq(["lo"])

    expect(result["worker"]).to eq(E2E::ShellNetwork::BODY)
    expect(result.dig("host", "stdout")).to include(E2E::ShellNetwork::BODY)
  end
end
