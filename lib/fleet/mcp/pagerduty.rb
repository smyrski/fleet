# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/mcp/pagerduty/client"
require "fleet/mcp/pagerduty/format"
require "fleet/mcp/pagerduty/scope"
require "fleet/mcp/pagerduty/reads"
require "fleet/mcp/pagerduty/writes"
require "fleet/mcp/pagerduty/server"

module Fleet
  module MCP
    # Platform tool service for PagerDuty (ADR-0011 §2, design §9.2), calling the REST API v2
    # directly. Mounted in the Rails app at /mcp/pagerduty; it serves runs only (no stdio).
    #
    #   read     incidents, incident, oncall, services, change_events
    #   write    add_note, acknowledge, reassign, escalate   (approval by default)
    #   always   resolve, create_incident                    (destructive in the catalog)
    #
    # Credential: kv, with `token` (a PagerDuty REST API key) and, for the write binding,
    # `from` (the email of the PagerDuty user writes are attributed to). Bind a read-only API
    # key to reads and a full-access key to writes (`credentials: { read: [...], write: [...] }`).
    # Configuration: PAGERDUTY_API_URL (required to mount; https://api.pagerduty.com, or
    # https://api.eu.pagerduty.com for an EU account), PAGERDUTY_MAX_BYTES (output cap).
    module Pagerduty
      class << self
        extend T::Sig

        sig { params(env: T::Hash[String, String]).returns(Server) }
        def from_env(env)
          api = env["PAGERDUTY_API_URL"].to_s
          raise ArgumentError, "PAGERDUTY_API_URL is required" if api.empty?

          Server.new(api: api, max_bytes: Integer(env.fetch("PAGERDUTY_MAX_BYTES", Server::DEFAULT_MAX_BYTES.to_s)))
        end
      end
    end
  end
end
