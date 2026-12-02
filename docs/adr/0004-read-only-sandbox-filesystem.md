# ADR-0004: Sandbox filesystems are read-only

- **Status:** Accepted
- **Date:** 2026-10-31

## Context

A writable sandbox lets an agent alter its own instructions, scripts, or tool binaries, and
lets state leak between steps outside the audited tool-result path.

## Decision

The sandbox root, agent bundle, CLI binaries, and rendered credential files are read-only
mounts enforced at the mount layer (`readOnlyRootFilesystem`, read-only volumes). The only
writable path is a size-capped tmpfs at `/tmp`, wiped at run end or per step. Data moves
between steps as tool results and blob references.

## Consequences

- No persistent working directory; multi-step file workflows become tool results.
- CLI and script policy need no filesystem regexes.
- Sandbox images must place caches and temp files under `/tmp`.
