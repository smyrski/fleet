# ADR-0005: Local toolchain is rbenv, Podman, Homebrew

- **Status:** Accepted
- **Date:** 2026-10-31

## Context

Developers need a Ruby version manager that supports multiple versions and a container
runtime for sandbox images and local Temporal.

## Decision

rbenv with ruby-build, pinned by `.ruby-version`. Podman for containers (no Docker). Tools
installed with Homebrew. The Temporal CLI dev server for local workflows.

## Consequences

- Sandbox image builds use `podman build`; CI uses the same Containerfiles.
- Anything that assumes a Docker socket must work with Podman's socket instead.
