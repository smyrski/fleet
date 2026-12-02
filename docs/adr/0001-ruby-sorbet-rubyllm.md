# ADR-0001: Platform language is Ruby with Sorbet; RubyLLM is the LLM abstraction

- **Status:** Accepted
- **Date:** 2026-10-31

## Context

The platform needs one language for the controller, gateway, Temporal workers, and the
in-sandbox agent, plus a provider-neutral LLM client. Candidates were Ruby with RubyLLM and
Python with LangChain. Agent authors' scripts are Python or Ruby regardless of this choice.

## Decision

Ruby, typed with Sorbet (`typed: strict`, `sorbet-runtime` at boundaries), using RubyLLM
behind a Fleet-owned `ModelRouter` interface. MCP clients use `ruby_llm-mcp`. Temporal via
the `temporalio` gem.

## Consequences

- Activity inputs and outputs are `T::Struct`s, which doubles as the payload codec contract.
- LangChain's orchestration layer is not needed because Temporal is the orchestrator.
- The Temporal Ruby SDK is the newest Temporal SDK; feature coverage is verified by the
  spike in `spike/temporal` and recorded in ADR-0006.
- RubyLLM's model registry seeds the price table; the platform still owns the table.
