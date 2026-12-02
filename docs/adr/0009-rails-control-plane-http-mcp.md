# ADR-0009: Rails control plane and HTTP-first MCP transport

- **Status:** Accepted
- **Date:** 2026-10-31

## Context

Phase 1 began with hand-rolled Rack services (gateway, MCP servers) and a Sequel-backed
registry. The user prefers HTTP MCP tools over stdio, and Rails over plain Rack for the
HTTP side of the platform.

## Decision

- The control plane is a **Rails application** (Rails 8.1): ActiveRecord registry
  (`Fleet::Registry::ActiveRecordStore`, SQLite in dev/test, Postgres in production),
  gateway, authority, and API as controllers, platform MCP servers mounted at `/mcp/<name>`
  through the `mcp` gem's Rails integration, and the UI later. Temporal workers boot the
  Rails environment and run as separate processes. Domain code stays in `lib/fleet` with
  explicit requires (not Zeitwerk-autoloaded, because `Fleet::MCP` does not follow Rails
  inflection).
- **MCP transport is streamable HTTP by default.** Catalog entries carry a `url`; platform
  servers are HTTP services; stdio is a local-dev fallback (`local_command`) and the form
  used nowhere in production.
- The per-agent scripts server runs inside the sandbox pod over streamable HTTP on
  `127.0.0.1:18790`, without Rails. The sandbox image stays Rails-free.

## Consequences

- One `Gemfile`, one coverage threshold (`lib/**` and `app/**`), Sorbet via Tapioca gem and
  DSL RBIs for ActiveRecord models.
- Sequel work from the first pass of Phase 1 is discarded in favor of ActiveRecord.
- The design doc's component table and §9.2 transport wording are updated to match.
