# ADR-0003: Agent scripts are exposed as MCP tools

- **Status:** Accepted
- **Date:** 2026-10-31

## Context

Agents may ship Python or Ruby scripts for deterministic behavior. A separate "script" tool
path would duplicate policy, audit, and schema handling that MCP tools already have.

## Decision

At bundle build the controller generates an agent-local MCP server named `scripts` that
exposes each declared script as a tool. Input schemas are derived from Python type hints
and docstrings or Ruby Sorbet `sig`s; authors never hand-write JSON Schema. Scripts run in
the sandbox under the same credential, egress, and read-only filesystem rules as CLIs.

## Consequences

- One tool path for the model, policy engine, audit trail, and UI.
- A Fleet SDK (`fleet` Python package, `Fleet::Tool` Ruby class) must exist before scripts do.
- A mature script can be promoted to a shared catalog server without changing callers.
