# ADR-0010: Platform MCP servers authenticate the bound credential as a bearer token

- **Status:** Superseded by ADR-0011 for platform tool services
- **Date:** 2026-11-01

## Context

The first design said the sandbox would authenticate to platform MCP servers (Loki,
Notion, mounted at `/mcp/<name>`, ADR-0009) with a run-scoped JWT from Vault's identity
engine, so a server's own secret, such as the Notion integration token, would never enter
a sandbox. That was never built. What was built is the catalog's credential model: an
entry declares a need (`engine`, `inject`), the agent binds a named credential to it
(`lib/fleet/controller/credential_binding.rb`), and the sandbox replaces the need's
`{{ credential.<name> }}` with the leased value when it opens the server
(`lib/fleet/sandbox/mcp_clients.rb`). The control-plane mounts check a bearer token
configured per mount (`FLEET_MCP_TOKENS`, `FLEET_MCP_TOKEN`; `lib/fleet/mcp/mounts.rb`).

## Decision

A platform or catalog MCP server reached from the sandbox receives the value of the
credential the agent binds to its catalog entry, as `Authorization: Bearer <value>` over
streamable HTTP (in the server's environment for the stdio fallback). There is no
run-scoped JWT for MCP servers. Design §9.2, §9.7 and §10 describe this model.

## Consequences

- The bound secret is leased into the sandbox and held there for the run. It is scoped by
  explicit binding (one named credential per need, never matched by engine, never an
  approval-gated one), revoked with the run's Vault token, and never placed in the
  transcript, tool results, activity payloads or Temporal history.
- A shell command or script does not receive a server's credential (it gets only its own
  CLI bindings), but the sandbox pod as a whole holds it, so egress policy and the
  isolation runtime are part of protecting it.
- Teams should bind a platform server a secret that opens that mount only. If they bind the
  upstream secret itself (the Notion integration token, say), that secret is in the
  sandbox. With the stdio fallback it always is.
- No identity-token endpoint or JWT verification is needed in the control plane. Revisiting
  per-run identity later would be a new ADR that supersedes this one.
