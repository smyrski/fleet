# ADR-0007: RubyLLM provider and MCP coverage spike results

- **Status:** Accepted (Anthropic, MCP, registry verified; other provider rows pending credentials)
- **Date:** 2026-10-31

## Context

The model router needs tool calling and usage reporting across Anthropic, OpenAI, Bedrock,
and an OpenAI-compatible self-hosted endpoint (Triton, vLLM), plus MCP tools over stdio and
streamable HTTP through `ruby_llm-mcp`. `spike/llm/run.rb` checks each; provider checks
run only when credentials are present. Versions: `ruby_llm` 1.16.0, `ruby_llm-mcp` 1.0.1,
`mcp` 1.8.2.

## Decision

| Provider / transport | Tool calling | Usage (in/out/cached) | Streaming | Notes |
|---|---|---|---|---|
| Anthropic | pass | pass (input, output, cached) | pass | `claude-sonnet-5-5`: tool called, 22 stream chunks, usage reported on the message. |
| OpenAI | pending | pending | pending | Run with `OPENAI_API_KEY`. |
| Bedrock | pending | pending | pending | Run with AWS credentials and `AWS_REGION`. |
| OpenAI-compatible (Triton/vLLM) | pending | pending | pending | Uses `RubyLLM.context` with `openai_api_base` so it coexists with real OpenAI. |
| MCP stdio | pass | n/a | n/a | `ruby_llm-mcp` client against an `mcp` gem stdio server: listed tools, called `add`, tools arrive as `RubyLLM::Tool` instances. |
| MCP streamable HTTP | pass | n/a | n/a | Same against the `mcp` gem `StreamableHTTPTransport` mounted as a Rack app on WEBrick (stateless, JSON responses). |
| Model registry | pass | | | Bundled registry lagged (no `claude-sonnet-5-5`); `RubyLLM.models.refresh!` with provider keys grew it from 1166 to 1455 models and returned the model with context window and pricing. Registry refresh at worker boot is therefore part of the router design. |

Chosen stack: RubyLLM for providers, `ruby_llm-mcp` for MCP clients, the official `mcp`
gem for the generated per-agent scripts server and platform MCP servers.

## Consequences

- Remaining provider rows are filled in the first time the spike runs with their keys; a
  failing provider row reopens this ADR.
- The brain worker refreshes the model registry at boot and on a timer, and never uses
  `assume_model_exists` for hosted providers; a model missing after refresh is a
  validation error, not a silent bypass.
- `on_tool_call` is deprecated in RubyLLM 1.16 in favor of `before_tool_call`; the
  router uses the latter.
- The `mcp` gem's streamable HTTP transport is a Rack app, so platform MCP servers can be
  plain Rack services behind the same auth middleware.
- Usage fields come back on the `RubyLLM::Message` (`input_tokens`, `output_tokens`,
  `cached_tokens`, `cache_creation_tokens`), which is what the cost ledger records.
