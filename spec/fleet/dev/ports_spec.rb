# typed: false
# frozen_string_literal: true

require "socket"
require "fleet/dev/config"
require "fleet/dev/ports"

RSpec.describe Fleet::Dev::Ports do
  let(:variables) { { "rails" => "FLEET_DEV_RAILS_PORT", "postgres" => "FLEET_DEV_POSTGRES_PORT" } }

  it "tells a listening port from a closed one" do
    server = TCPServer.new("127.0.0.1", 0)
    port = server.addr[1]
    expect(described_class::LISTENING.call(port)).to be(true)
    server.close
    expect(described_class::LISTENING.call(port)).to be(false)
  end

  it "passes when every wanted port is free" do
    expect { described_class.check!({ "rails" => 1 }, variables: variables, probe: ->(_) { false }) }
      .not_to raise_error
  end

  it "names every busy port, its variable and the container holding it" do
    wanted = { "rails" => 53_000, "postgres" => 55_432 }
    owners = { 55_432 => "coi-postgres-1" }
    expect { described_class.check!(wanted, variables: variables, owners: owners, probe: ->(_) { true }) }
      .to raise_error(Fleet::Dev::Error, <<~MSG.chomp)
        ports in use, nothing was started:
          rails: 127.0.0.1:53000 is in use by another process; set FLEET_DEV_RAILS_PORT to a free port
          postgres: 127.0.0.1:55432 is in use by container coi-postgres-1; set FLEET_DEV_POSTGRES_PORT to a free port
      MSG
  end

  it "maps host ports, including ranges, to the containers publishing them" do
    output = "coi-postgres-1\t0.0.0.0:5432->5432/tcp, 127.0.0.1:8025->8025/tcp\n" \
             "qdrant\t127.0.0.1:6333-6334->6333-6334/tcp\n" \
             "no-ports\t\n" \
             "bare\n"
    expect(described_class.owners(output))
      .to eq(5432 => "coi-postgres-1", 8025 => "coi-postgres-1", 6333 => "qdrant", 6334 => "qdrant")
    expect(described_class.owners("")).to eq({})
  end
end
