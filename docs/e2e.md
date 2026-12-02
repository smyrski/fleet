# End-to-end tests

Every feature gets an end-to-end spec that runs against a real database. The suite in
`spec/e2e/` drives Fleet the way production does. A webhook or API call goes through the
real gateway into Postgres and starts `AgentRunWorkflow` on Temporal. The brain, control,
and sandbox workers execute it as real processes, and the spec then reads Postgres to
check what they wrote. Only the model provider is fake. It is a scripted HTTP server that
the brain reaches through RubyLLM's normal API base settings, so no code is stubbed
inside any process.

## Running it

```sh
bundle exec rake e2e                          # whole suite: up, migrate, start, run, tear down
SPEC=spec/e2e/alert_triage_spec.rb bundle exec rake e2e   # one file
bundle exec rspec -O .rspec-e2e spec/e2e/alert_triage_spec.rb:12   # one example
```

Requirements: podman with a running machine (`podman machine start` on macOS) and a
compose provider (`podman compose` uses `docker-compose` or `podman-compose`). The first
run pulls the images and builds `localhost/fleet/e2e-fake-llm:1`. After that a full
run takes about a minute and a half, mostly container start-up and teardown. With
`FLEET_E2E_KEEP=1` and the containers already up, the current specs take about 15 to 20
seconds.

`rake e2e` is not part of the default `rake`, and `.rspec` excludes `spec/e2e`, so plain
`bundle exec rspec` skips it too. CI runs it in the `e2e` job (`.github/workflows/ci.yml`)
with podman and a pinned `podman-compose`.

| Variable | Effect |
|---|---|
| `FLEET_E2E_KEEP=1` | Leave the containers up after the suite, and reuse them on the next run (much faster when iterating). Processes are always restarted. Remove the containers with `podman compose -p <project> -f compose.e2e.yaml down -v`. |
| `FLEET_E2E_PROJECT` | Compose project name. Default `fleet-e2e-<sha256 of the checkout path>`, so every worktree gets its own containers. |
| `FLEET_E2E_POSTGRES_PORT`, `FLEET_E2E_SOURCE_DB_PORT`, `FLEET_E2E_TEMPORAL_PORT`, `FLEET_E2E_FAKE_LLM_PORT`, `FLEET_E2E_VAULT_PORT`, `FLEET_E2E_RAILS_PORT`, `FLEET_E2E_FAKE_SLACK_PORT`, `FLEET_E2E_FAKE_STS_PORT`, `FLEET_E2E_FAKE_OTLP_PORT`, `FLEET_E2E_FAKE_SIEM_PORT`, `FLEET_E2E_FAKE_FINANCE_PORT`, `FLEET_E2E_FAKE_LOKI_PORT`, `FLEET_E2E_FAKE_NOTION_PORT`, `FLEET_E2E_FAKE_KUBE_PORT`, `FLEET_E2E_FAKE_PROMETHEUS_PORT`, `FLEET_E2E_FAKE_PAGERDUTY_PORT` | Pin a host port. By default each is ephemeral, chosen by podman (or by the harness for Rails and the in-process fakes), so parallel checkouts never collide. |
| `FLEET_E2E_VAULT=1` | Also start dev Vault (compose profile `vault`, root token `root`) and give it to the control worker. The Phase 1 run path does not need Vault: runs without it get no credentials. `spec/e2e/database_trigger_spec.rb` needs it (it configures the database secrets engine against `source-db`) and skips without it, and so do the run examples in `spec/e2e/credential_binding_spec.rb` (they write KV secrets, with `path` as `secret/<path>` and the data under `secret/data/<path>`) and `spec/e2e/credential_engines_spec.rb` (it connects a second database-engine config, `e2e-sandbox-source`, to `source-db` for a script's database user, and uses the GitHub App key the harness writes to `secret/fleet/e2e/github-app`), `spec/e2e/orphans_spec.rb` (its abandoned subagent's script leases a user from the same database-engine config, which the reaper must see dropped), and `spec/e2e/tool_services_spec.rb` (the run's tool token, the Loki mount's server-side lease, and dev Vault's kubernetes engine against the fake Kubernetes API), `spec/e2e/kubernetes_tools_spec.rb` (the kubernetes mount's read and approval-gated write leases from that engine), `spec/e2e/pagerduty_tools_spec.rb` (the pagerduty mount's read and write leases), `spec/e2e/postgres_tools_spec.rb` (a third database-engine config, `e2e-pg-source`, whose read-only and read-write roles the postgres mount leases per run against `source-db`; `FLEET_PG_HOSTS=127.0.0.1` lets the mount reach it), and `spec/e2e/github_tools_spec.rb` (the github mount's read-only and approval-gated write tokens from the broker, which reads the app key from dev Vault and records the tokens there). Control writes each run's Vault policy from its plan, so no spec writes one. |
| `FLEET_E2E_APPA=1` | Also run the real OpenAPPA runtime (compose profile `appa`): the v0.38.1 image pinned by digest, loaded with the policy the harness generates from `spec/e2e/fixtures/appa_runtime/agents/e2e-appa` before `up`, and an `appa-loopback` socat sidecar in its network namespace that forwards the runtime's `127.0.0.1:18788` (the authority binding) to the relay a local sandbox serves on the host while it executes a remedy (`FLEET_E2E_APPA_RELAY_PORT`, shared by every sandbox, which take turns on it; on Linux the relay listens on every interface, since `host.containers.internal` is the host's address there). Every sandbox's hook client uses it (`APPA_RUNTIME_URL`); the other e2e agents observe, so it never blocks them. `spec/e2e/appa_runtime_spec.rb` needs it and skips without it. `FLEET_E2E_APPA_PORT` pins the runtime's host port (it is pinned by the harness anyway, since the spec restarts the runtime). |
| `FLEET_E2E_AWS_EMULATOR=1` | Also run the Floci AWS emulator (compose profile `aws-emulator`: `floci/floci:2.3.0`, pinned by digest, about 85 MB compressed and 251 MB unpacked) and point the `aws` mount at it through the AWS router (below). `spec/e2e/aws_emulator_spec.rb` needs it and `FLEET_E2E_VAULT=1`, and skips without them; `spec/e2e/aws_tools_spec.rb` keeps its fake AWS either way. `FLEET_E2E_AWS_EMULATOR_PORT` pins the emulator's host port, `FLEET_E2E_AWS_ROUTER_PORT` the router's. See "AWS emulator" below. |
| `FLEET_E2E_IMAGE=1` | Build the platform image and run `spec/e2e/platform_image_spec.rb` against it (see "Platform image" below); the spec skips without it. |
| `FLEET_E2E_SANDBOX_IMAGE=1` | Build the sandbox image and run `spec/e2e/shell_network_spec.rb` in it (see "Shell network" below); the spec skips without it. |
| `PODMAN_COMPOSE_PROVIDER` | Standard podman setting; CI sets `podman-compose`. |

### What runs

| Piece | Where | Notes |
|---|---|---|
| `postgres` | compose | Registry, Postgres 17, tmpfs. Rails env `e2e` (`config/environments/e2e.rb`) migrates it with `bin/rails db:migrate`. |
| `source-db` | compose | A separate Postgres (`source`/`source`, db `source`) for database-trigger specs to poll. |
| `sqs` | compose | ElasticMQ 1.7.1 (`softwaremill/elasticmq-native`, pinned by digest), an SQS-compatible queue in memory. Queue-trigger specs create their own queues and dead-letter queues through the SQS API; agents name them as `http://127.0.0.1:<port>/000000000000/<queue>` (`FLEET_E2E_SQS_PORT` pins the port). |
| `temporal` | compose | `temporal server start-dev`, in memory. |
| `fake-llm` | compose | `bin/fleet-fake-llm` (`lib/fleet/testing/fake_llm`), with code mounted from the checkout. |
| `vault` | compose, profile `vault` | Optional dev Vault. |
| `appa`, `appa-loopback` | compose, profile `appa` | The real OpenAPPA runtime and its loopback forwarder (above). |
| `aws-emulator` | compose, profile `aws-emulator` | Floci 2.3.0, a local AWS emulator, in memory, with EC2, ECS and RDS in mock mode (no container socket; instances, tasks and databases are records). Dev Vault reaches it at `http://aws-emulator:4566` on the compose network. |
| Rails server | host process | `bin/rails server`: gateway, `/healthz`, the platform tool service mounts (`/mcp/loki` with `LOKI_URL` at the fake Loki, `/mcp/notion` with `NOTION_DATABASES`; both read dev Vault with the root token when `FLEET_E2E_VAULT=1`), and the Slack endpoints (`SLACK_SIGNING_SECRET` is `E2E::Stack::SLACK_SIGNING_SECRET`). |
| `fake-slack` | spec process thread | `Fleet::Testing::FakeSlack::App` on WEBrick (`spec/e2e/support/fake_slack_server.rb`); `SLACK_API_URL` points the gateway and the control worker at it. |
| `fake-sts` | spec process thread | `Fleet::Testing::FakeSts::App` on WEBrick (`spec/e2e/support/irsa.rb`); `AWS_ENDPOINT_URL_STS` points the brain at it. Dev Vault's AWS engine assumes roles there too (`sts_endpoint` at `host.containers.internal`), and the `aws` mount asks it GetCallerIdentity. |
| `fake-otlp` | spec process thread | `Fleet::Testing::FakeOtlp::App` on WEBrick (`spec/e2e/support/observability.rb`); `OTEL_EXPORTER_OTLP_ENDPOINT` points every process (Rails, brain, control, and the sandboxes through control) at it, with `OTEL_BSP_SCHEDULE_DELAY=200`. Tracing is on in the whole stack. |
| `fake-siem` | spec process thread | `Fleet::Testing::FakeSiem::App` on WEBrick (same file); `FLEET_SIEM_URL` points the control worker's SIEM exporter at it (`FLEET_SIEM_INTERVAL_MS=200`, `FLEET_SIEM_GAP_GRACE_MS=1000`). |
| `fake-finance` | spec process thread | `Fleet::Testing::FakeFinance::App` on WEBrick (`spec/e2e/support/chargeback.rb`), a finance intake that books each chargeback statement once per `Idempotency-Key`; `FLEET_CHARGEBACK_URL` points the control worker's chargeback push at it (`FLEET_CHARGEBACK_INTERVAL_MS=200`). `PUT /_fake/mode {"lose_replies": n}` books the next n deliveries but answers 504, so a spec can watch a redelivery. |
| `fake-github` | spec process thread | `Fleet::Testing::FakeGithub::App` on WEBrick (`spec/e2e/support/github_app.rb`) with an installation for `e2e-org`; `FLEET_GITHUB_API_URL` points the gateway's GitHub broker and the control worker at it, and `FLEET_GITHUB_APP_ID` / `FLEET_GITHUB_APP_KEY` name the app whose per-stack key the harness writes to dev Vault. The same server answers the `github` tool service's REST calls from `FakeGithubApi` (`spec/support/fake_github_api.rb`: the payments-api and web repositories of `e2e-org`, with pull requests, issues, commits, contents, Actions runs, check runs and the Git Data API), only for installation tokens the app issued and still holds live, within their repositories and permissions (`App#scope_of`). `FLEET_E2E_FAKE_GITHUB_PORT` pins its port. |
| Brain worker | host process | `bin/fleet-brain` with `FLEET_BOOT_FILE=config/environment.rb`. `ANTHROPIC_API_BASE`, `OPENAI_API_BASE`, `BEDROCK_API_BASE`, and `FLEET_TRITON_BASE_URL` all point at the fake LLM, and `FLEET_MODEL_CONFIG` points at a generated copy of `lib/fleet/model_config.yaml`. Bedrock credentials come from IRSA, as on EKS (`E2E::IRSA`): `AWS_ROLE_ARN` and `AWS_WEB_IDENTITY_TOKEN_FILE` (a token file under `tmp/e2e/<project>/irsa/`), no static keys, with STS at the fake STS. |
| `fake-pagerduty` | spec process thread | `E2E::FakePagerduty` (`spec/e2e/support/fake_pagerduty.rb`): a small in-memory PagerDuty REST API v2 (incidents, alerts, log entries, notes, services, on-calls, change events, with v2-shaped objects from `spec/support/pagerduty_api.rb`) that applies the writes the `pagerduty` mount makes and records each request's `Authorization` and `From`. `PAGERDUTY_API_URL` points the Rails server at it, with `PAGERDUTY_MAX_BYTES=4096` so the spec reaches the output cap. |
| `fake-loki`, `fake-kube` | spec process threads | `E2E::ToolServices` (`spec/e2e/support/tool_services.rb`): a fake Loki HTTP API the `loki` mount calls, recording each request's `Authorization` and `X-Scope-OrgID`, and a fake Kubernetes API that answers the TokenRequest dev Vault's kubernetes engine makes for a role bound to an existing service account (with a JWT-shaped token, whose claims Vault reads for the lease's TTL). The fake Kubernetes API binds where `host.containers.internal` reaches the host (every interface on Linux), since Vault calls it from its container. Every other request goes to the kubernetes tool service's fake API (`spec/support/fake_kubernetes.rb`, the payments scenario, reset per spec with `kube.reset_api`), which opens only to a token Vault had it issue; `FLEET_K8S_CLUSTERS` points the `kubernetes` mount at it. |
| `fake-prometheus` | spec process thread | `E2E::ToolServices::FakePrometheus` (`spec/e2e/support/fake_prometheus.rb`): the Prometheus HTTP API v1 the `prometheus` mount calls (`PROMETHEUS_URL`), with a payments namespace's vector, matrix (on the requested grid), alerts, rules, targets and series, a 3000-series vector for `e2e_big_metric`, and a 400 `bad_data` parse error for a query with unbalanced parentheses. Requests are recorded with `Authorization` and `X-Scope-OrgID`. `spec/e2e/prometheus_tool_service_spec.rb` (needs `FLEET_E2E_VAULT=1`) runs every prometheus tool and Loki's `labels` and `series` through the mounts with leased credentials, a pinned tenant and namespace matcher, and checks the output cap and that a PromQL error and an out-of-scope query are tool errors. |
| `fake-aws` | spec process thread | `E2E::ToolServices::FakeAws` (`spec/e2e/support/fake_aws.rb`, port `FLEET_E2E_FAKE_AWS_PORT`): CloudWatch `GetMetricData` (AWS JSON 1.0) and Auto Scaling `DescribeAutoScalingGroups`, `SetDesiredCapacity`, `DescribeScalingActivities` (query protocol), for the `aws` mount (`FLEET_AWS_REGIONS=us-east-1`, `FLEET_AWS_ENDPOINTS` at it, STS at the fake STS). Only keys the fake STS issued open it; each call is recorded with the access key, region and service of its SigV4 scope. `spec/e2e/aws_tools_spec.rb` (needs `FLEET_E2E_VAULT=1`) leases both credentials from dev Vault's AWS engine, gates `set_desired_capacity` from turn 1 and runs it once with the approval-gated credential, reads with the read credential, and checks a foreign region and an unlisted `call` are refused and no key reaches the transcript or audit log. |
| `aws-router` | spec process thread | `E2E::AwsEmulator::Router` (`spec/e2e/support/aws_emulator.rb`), only with `FLEET_E2E_AWS_EMULATOR=1`: the `aws` mount's only endpoint (`FLEET_AWS_ENDPOINTS={"default": ...}`, so STS too). A request signed with a key the fake STS issued goes to the fake STS (STS calls) or the fake AWS; any other goes to the emulator unchanged, so both aws specs share one stack. |
| Control worker | host process | `bin/fleet-control` with the same boot file and `FLEET_SANDBOX_MODE=local`. `FLEET_PLATFORM_MCP_URL` (`<gateway>/mcp`) tells it, and through it each sandbox, where the tool service mounts are. `FLEET_GATEWAY_URL` and `FLEET_DATABASE_TRIGGER_SECRET` are set so database pollers deliver to the e2e gateway, and `FLEET_QUEUE_TRIGGER_SECRET` turns the queue consumers on, re-reading the registry every two seconds (`FLEET_QUEUE_SYNC_SECONDS=2`). The consumers sign their SQS calls with the same IRSA setup as the brain (session name `fleet-control-<host>`), so control also calls the fake STS. Slack is on (`SLACK_BOT_TOKEN`, `SLACK_API_URL`): runs with a Slack thread or an output channel notify the fake Slack, and every other run's notifications fall back to the log. |
| Sandbox worker | host process per run | Spawned by control's `LocalBackend` (`bin/fleet-sandbox`). |

Everything for one project lives in `tmp/e2e/<project>/`:

- `logs/` holds `rails.log`, `brain.log`, `control.log`, `migrate.log`, and `compose.out`.
- `sandboxes/<run_id>/sandbox.log` holds each sandbox's log.
- `bundles/` holds the built agent bundles.
- `stack.env` holds every URL and variable the processes got.

Source `stack.env` to poke at a kept stack by hand, for example with
`temporal workflow list --address $TEMPORAL_ADDRESS` or `psql $DATABASE_URL`. When an
example fails, the harness prints the tail of every process log.

### Coverage

The e2e suite is not part of the SimpleCov gate. `spec/e2e/e2e_helper.rb` does not load
`spec_helper`, and the code under test runs in other processes that SimpleCov cannot see.
The 100% line and branch gate stays on the unit and request suite (`rake`), which is fast
and deterministic. That includes the fake LLM in `lib/fleet/testing/`, which is ordinary
library code with its own unit specs (`spec/fleet/testing/`). The harness itself
(`spec/e2e/support/`) is spec code and, like `spec/support/`, outside coverage.

## The fake LLM

`Fleet::Testing::FakeLLM::App` (`lib/fleet/testing/fake_llm/`) implements just enough of
three provider APIs:

- `POST /v1/messages` is the Anthropic Messages API. It returns `text` and
  `tool_use` blocks, `stop_reason`, and `usage` with `cache_read_input_tokens` and
  `cache_creation_input_tokens`. A body with `"stream": true` gets server-sent events
  (see [Streaming](#streaming)).
- `POST /v1/chat/completions` is OpenAI-compatible (OpenAI, Triton, vLLM). It returns
  `tool_calls` with JSON-string arguments, `finish_reason`, and `usage` where
  `prompt_tokens` includes the cached tokens, with
  `prompt_tokens_details.cached_tokens` and `cache_write_tokens` reported separately.
  A body with `"stream": true` gets `chat.completion.chunk` events.
- `POST /model/<model id>/converse` is Bedrock Converse and
  `POST /model/<model id>/converse-stream` is Bedrock ConverseStream, the paths RubyLLM's
  Bedrock provider calls. The SigV4 signature is not checked, but the request log keeps the
  `Authorization` header's access key id and scope (the signature is redacted), so a spec
  can tell which credentials signed it. The model id comes from the path. It returns `text` and `toolUse` blocks, `stopReason`, and `usage` where
  `inputTokens` excludes the cache, with `cacheReadInputTokens`, `cacheWriteInputTokens`
  and a `totalTokens` that adds them all up, as Bedrock reports them. RubyLLM resolves
  Claude models to their regional inference profile (`us.anthropic...`), which is the
  id the fake sees. Bedrock's model listing is not served, so the registry refresh keeps
  the bundled Bedrock models.
- `GET /v1/models` lets RubyLLM's registry refresh at brain boot succeed offline.

It answers from a script that each spec loads, and it records every request.

`Fleet::Testing::FakeLLM::CachePrefix` reads a recorded request's cacheable prefix the
way the provider would: its units (tools, system blocks, message blocks or whole
messages) as JSON with the cache markers removed, how many of them the last marker
covers (`cache_control`, a Converse `cachePoint`, or for OpenAI-compatible APIs
everything before the trailing message), and the marker count. `current.extends?(previous)`
checks that a request starts with everything the one before left in the cache, byte for
byte. `spec/e2e/prompt_caching_spec.rb` uses it on three-turn runs through Anthropic,
Bedrock and OpenAI.

### Fixture format

A fixture is YAML or JSON with an ordered list of responses. Put shared fixtures in
`spec/e2e/fixtures/llm/<name>.yaml` and load them with `fake_llm.load("<name>")`, or pass
the same structure as a Hash.

```yaml
name: echo-then-answer          # optional; shows up in "no match" errors
responses:
  - match:                      # optional; every key given must hold
      contains: "Trigger source"   # substring anywhere in the conversation (system + messages)
    text: "Checking the alert."
    tool_calls:
      - name: scripts__echo     # the tool name the model sees
        arguments: { text: "e2e alert" }
        # id: toolu_123         # optional; default toolu_fake_<request>_<index> / call_fake_...
    usage: { input_tokens: 1200, output_tokens: 40, cache_read_tokens: 0, cache_creation_tokens: 3000 }
  - match:
      tool: scripts__echo       # the most recent tool result came from this tool
      tool_result: "E2E ALERT"  # substring of that tool result
    text: "Echo returned E2E ALERT."
```

Response keys:

| Key | Default | Meaning |
|---|---|---|
| `match` | matches anything | When this response applies; see below. |
| `text` | `""` | Assistant text. |
| `tool_calls` | `[]` | List of `{name, arguments, id?}`. Any tool call makes the stop reason `tool_use` / `tool_calls`. An argument may be `{from_tool_result: <regex>, occurrence?: n}`: the first capture group of the n-th match (default 1) in the latest tool result, for values only the run knows, such as an OpenAPPA offer id; no match fails the request with a 400. |
| `usage` | 10 in, 5 out, 0 cache | `input_tokens` (uncached), `output_tokens`, `cache_read_tokens`, `cache_creation_tokens`. Integers only. |
| `stop_reason` | derived | Overrides `stop_reason` / `finish_reason`. |
| `error` | none | `{status: 400-599, type?, message?}` returns a provider error instead. For example, `529 overloaded_error` exercises fallbacks. |
| `hold` | none | A gate name. The response waits until the spec opens the gate (`fake_llm.open_gate(name)`), so a spec can act while the run is mid-turn. It fails with a 400 if the gate stays shut for `FAKE_LLM_HOLD_TIMEOUT_MS` (default 120000). |
| `repeat` | `false` | When true, the response is never used up. |
| `stream` | see below | How a streamed answer is paced. Ignored when the request does not stream. |

Match keys. All are optional, and all given keys must hold:

| Key | Holds when |
|---|---|
| `contains` | The substring appears anywhere in the conversation text: the system prompt, every message's text, and every tool result. |
| `last_message` | The substring appears in the final message. The Fleet brain always ends a request with a `Run context: ...` trailer message, so for Fleet prompts use `contains` or `tool_result` instead. |
| `tool_result` | The substring appears in the most recent tool result. |
| `tool` | The most recent tool result came from this tool name (exact). |
| `api` | `anthropic`, `openai` or `bedrock` (exact). |
| `model` | The request's model id (exact). |

Each request gets the first response, in order, that is not used up and whose match
holds. If none qualifies, the fake answers 400 `invalid_request_error`. The message names
the request number, the script, and the end of the conversation. The brain treats a 400
as non-retryable, so the run fails right away with that message in its summary instead
of hanging.

The format is plain data with no Ruby in it. `Fleet::Testing::FakeLLM::Script.load_file`
parses it. It is also the model half of a `fleet test` case: a case's `model:` list is a
script's `responses`, and `model_file:` names a script file (author guide §6). By default
`fleet test` serves the script from a fake running in its own process; with
`--fake-llm URL` it loads it into this one through `PUT /_fake/script`.
`spec/e2e/fleet_test_spec.rb` runs the example agent's cases that way, with
`--database-url` and `--temporal` pointing at the stack.

### Streaming

A streamed request (`"stream": true`, or Bedrock's `converse-stream` path) gets the same
scripted answer as the provider's event stream, with the same ids and usage as the
non-streamed body. `match`, the request log (`api` stays `anthropic`, `openai` or
`bedrock`; the body shows `stream`), `hold` (it waits before any byte is sent) and
`error` (a non-200 JSON error, as without streaming) work the same.

| API | Content type | Events, in order |
|---|---|---|
| Anthropic | `text/event-stream` | `message_start` (id, model, `usage` with `input_tokens`, `cache_read_input_tokens`, `cache_creation_input_tokens`, `output_tokens: 1`), `ping`; for the text, `content_block_start`, one `content_block_delta` (`text_delta`) per piece, `content_block_stop`; per tool call, `content_block_start` (`tool_use` with id, name, `input: {}`), `content_block_delta` (`input_json_delta`) per piece of the JSON arguments, `content_block_stop`; `message_delta` (`stop_reason`, `usage.output_tokens`), `message_stop`. Each is `event: <type>` plus `data: <json>`. |
| OpenAI | `text/event-stream` | `data:` chunks: `delta: {role, content: ""}`, a `content` delta per piece, per tool call a `tool_calls` delta with index, id and name and then `arguments` deltas, a chunk with `finish_reason`, the usage chunk (`choices: []`, `usage` as above) when `stream_options.include_usage` is set, then `data: [DONE]`. |
| Bedrock | `application/vnd.amazon.eventstream` | AWS event-stream messages (`:event-type`, `:content-type: application/json`, `:message-type: event`, CRC32s): `messageStart`, a `contentBlockDelta` (`delta.text`) per piece, `contentBlockStop`; per tool call `contentBlockStart` (`start.toolUse` with id and name), `contentBlockDelta` (`delta.toolUse.input`) per piece, `contentBlockStop`; `messageStop` (`stopReason`), `metadata` (`usage` as above, `metrics`). |

An empty text block is left out next to tool calls, as without streaming.

`stream` keys, all optional:

| Key | Default | Meaning |
|---|---|---|
| `chunk_chars` | `16` | Characters per piece of text and of JSON tool arguments. |
| `delay_ms` | `0` | Milliseconds between events. |
| `pause_after_chars` | none | With `pause_gate`: stop once this many text characters are out (all of the text if it is shorter; before any if 0) and wait for the gate. |
| `pause_gate` | none | The gate name, opened with `POST /_fake/gates/<name>`. If it stays shut for `FAKE_LLM_HOLD_TIMEOUT_MS`, the connection is cut mid-body (no final chunk), so the client sees a broken response. |

```yaml
responses:
  - text: "Looking at the pod logs now, then I will restart it."
    stream: { chunk_chars: 8, pause_after_chars: 24, pause_gate: half-written }
```

A spec can wait for the first half of that text, kill the brain worker while the gate is
shut, then open the gate and check what the restarted worker does. The body is chunked: WEBrick sends
each event as it is written. A client that hangs up ends the stream quietly. In unit specs,
WebMock's Net::HTTP adapter reads a real response whole before yielding it, so specs that
watch events arrive switch WebMock off (`spec/fleet/testing/fake_llm/support/live_server.rb`).

### Control endpoints

| Endpoint | Purpose |
|---|---|
| `PUT /_fake/script` | Load a script (JSON body). This clears the request log and gates. |
| `POST /_fake/reset` | Empty script, log, and gates. |
| `GET /_fake/requests` | `{"requests": [...]}`, oldest first. Each entry has `seq`, `api`, `path`, `headers` (`anthropic-version` and `anthropic-beta`; `x-api-key`, `x-amz-security-token` and a bearer `authorization` shown only as `[redacted]`; a SigV4 `authorization` as `AWS4-HMAC-SHA256 Credential=<key>/<scope>, SignedHeaders=..., Signature=[redacted]`), `body` (the parsed request), `response_index` (null if unmatched), `hold`, and `status`. |
| `POST /_fake/gates/<name>` | Open a gate. It stays open until the next load or reset. |
| `GET /_fake/health` | Liveness. |

## Helpers

`spec/e2e/e2e_helper.rb` includes `E2E::Helpers` (`spec/e2e/support/helpers.rb`) in every
example tagged `:e2e`.

| Helper | What it does |
|---|---|
| `deploy_agent(dir = "e2e-echo")` | Builds the agent directory (a path, or a name under `spec/e2e/agents/`) into a bundle and deploys it in Postgres through `Rollout::Manager#deploy`, the way the controller does on merge: the active version, or a canary of the active one when its `agent.yaml` says `metadata.rollout: canary`. Memoized per directory. Returns the `AgentVersionRecord`. `spec/e2e/canary_rollout_spec.rb` deploys three directories of one agent (`e2e-canary`, `-bad`, `-good`); the control worker's canary sweep runs every two seconds (`FLEET_ROLLOUT_SWEEP_SECONDS`). |
| `fake_llm.load(name_or_hash)` | Loads a fixture. Also: `fake_llm.requests`, `fake_llm.wait_for_requests(n)`, `fake_llm.open_gate(name)`, `fake_llm.reset`. |
| `gateway.alertmanager(team, agent, payload)`, `gateway.grafana(...)` | POST the webhook with the harness's bearer secret. Returns a `Reply` with `status` and parsed `body`. |
| `gateway.pagerduty(team, agent, payload, secret: nil)` | POST a PagerDuty v3 delivery signed as PagerDuty signs it (`X-PagerDuty-Signature: v1=<hex HMAC>`), with the agent's own `pagerduty:<team>/<agent>` secret, else the shared `pagerduty` one, unless `secret` is given. |
| `gateway.start_run(team, agent, input, dedupe_key: ...)` | `POST /api/runs`. |
| `stack.restart_process(name)`, `stack.kill_process(name)`, `stack.start_process_again(name)` | Kill one of the stack's processes (`"brain"`, `"control"`, `"rails"`) with KILL, as a crash would, and start it again with the same command; the restart waits until it is serving (polling Temporal, or `/healthz`). Its log continues in the same file after a `==== respawned ====` line. |
| `gateway.run(run_id)`, `gateway.signal(run_id, name, payload)` | `GET /runs/:id`, `POST /runs/:id/signals/:name`. |
| `alertmanager_payload(fingerprint:, status:, labels:, annotations:)`, `grafana_payload(...)` | Build valid webhook bodies with one alert. `status: "resolved"` builds the resolve. |
| `pagerduty_payload(name, incident_id:, event_id: <fresh>, **incident_fields)` | A PagerDuty v3 delivery from `spec/e2e/fixtures/pagerduty/<name>.json` (`incident_triggered`, `incident_acknowledged`, `incident_resolved`, `incident_annotated`, `service_updated`, `pagey_ping`; written from the published v3 payload shape) about `incident_id`, with the given incident fields (`urgency:`, `title:`, `service:`) merged in. Reuse an `event_id` to simulate PagerDuty's retry. The request and unit specs read the same files (`spec/support/pagerduty_fixtures.rb`). |
| `wait_for_workflow(workflow_id)` | Waits for the Temporal workflow to close and returns its result (the `RunOutcome` hash). |
| `wait_for_run(run_id, status: nil)` | Polls Postgres until the run is terminal (or reaches `status`) and returns the `RunRecord`. |
| `run_row(run_id)`, `transcript(run_id)`, `costs(run_id)`, `audit_events(run_id)`, `trigger_events(dedupe_key:)` | Read the registry as the workers wrote it. `transcript` returns `MessageRecord`s in order, and `costs` returns ledger rows with `usage` parsed. |
| `store` | A `Fleet::Registry::ActiveRecordStore` on the e2e Postgres, for anything else. ActiveRecord models (`::Registry::Run`, ...) work too. |
| `source_db` | A `PG::Connection` to the separate source database. It is closed after each example. |
| `temporal` | A `Temporalio::Client` on the e2e Temporal. |
| `stack` | `E2E::Stack`: URLs (`gateway_url`, `fake_llm_url`, `database_url`, `source_database_url`, `temporal_address`), `bundle_root`, and `log_tail`. |

The gateway runs with a platform daily cap of `E2E::Stack::PLATFORM_DAILY_USD` (10000 USD),
far above anything an ordinary spec spends. `spec/e2e/quotas_spec.rb` fills the ledger up
to it with a reservation it releases afterwards.

Every process gets `FLEET_PLATFORM_VALUES` pointing at `<work_dir>/platform_values.yaml`:
`deploy/platform/values.yaml` plus the team caps in `E2E::PlatformValues::TEAMS`
(`spec/e2e/support/platform_values.rb`). Teams `e2e-teamcap` (2.50 USD a day, critical
triggers let through) and `e2e-teamstrict` (0.50 USD a day, `critical_bypass: false`) are
capped there; only `spec/e2e/team_quotas_spec.rb` deploys agents in them (copies of
`e2e-quota` without agent quotas), so no other spec is capped. Add a team there rather than
capping `e2e`. The same spec races 40 threads across two agents of a fresh team on the
Postgres ledger and checks that exactly the cap is admitted.
The same file maps team `e2e-cb-alpha` to cost center `CC-ALPHA` (and caps nothing);
`e2e-cb-beta` has no cost center, so its spend is unmapped.

`spec/e2e/chargeback_spec.rb` (design §13 "Chargeback") copies `e2e-sub-parent` into
`e2e-cb-alpha` (allowed to spawn `e2e-cb-beta/cb-child`) and `e2e-sub-child` into
`e2e-cb-beta`, runs a parent with its cross-team child and a solo child run with the
`chargeback` LLM fixture, then moves their ledger rows into January 2025 (only an ended
month closes; the spec owns 2025-01 and 2025-02 and clears them first). It closes the month
through the API twice at once and checks the statements against `SUM` over the ledger per
root team to the micro-dollar, the child's spend under the parent's team, the cost center
and the unmapped amount, the CSV's sum, the push to the fake finance intake (once per
statement, as stored, audited once), the SIEM record and the team's UI page. A later run
backdated into the closed January leaves its statement unchanged and shows up as February's
adjustment; February's first push loses its reply and is redelivered under the same key.

Webhook secrets are in `E2E::Stack::WEBHOOK_SECRETS`, one each (`e2e-<source>`) for
`alertmanager`, `grafana`, `generic`, `api`, `database` (the HMAC secret the pollers
sign with), `queue`, `appa` and `pagerduty`, plus `pagerduty:e2e/e2e-pagerduty`, the
e2e-pagerduty agent's own subscription secret. The generated model config keeps the platform providers and prices but
remaps the aliases to `anthropic/claude-sonnet-4-5` and `claude-haiku-4-5`
(`E2E::Stack::MODEL_ALIASES`), which the bundled RubyLLM registry knows, so routing and
pricing work offline. Triton models (`triton/<model>`) reach the fake LLM's
`/v1/chat/completions`, and Bedrock models (`bedrock/<model>`) its Converse path. The
brain's registry refresh may fetch live models.dev prices when the machine is online, so
a spec that asserts on the price of a model not in the platform price table pins it in
`E2E::MODEL_PRICES`, which the generated config adds to `prices`.

The web UI runs with `FLEET_UI_AUTH=oidc`. A spec acts as the OIDC proxy: it sends
`X-Fleet-Proxy-Secret: E2E::Stack::UI_PROXY_SECRET` with `X-Forwarded-Email` and
`X-Forwarded-Groups` (team names, or `platform` for every team). `gateway.get(path,
headers:)` returns the page's HTML in `raw`. See `spec/e2e/web_ui_spec.rb`.
`spec/e2e/catalog_spec.rb` covers the agent catalog: it deploys team `catalog`'s agents
from `spec/e2e/agents/catalog-*` (catalog-triage v1, then v2 as a 10% canary with
`auto: false` so the control worker's sweep leaves it active, and catalog-fanout with
subagents, a kv credential behind the Loki server and OpenAPPA in enforce mode), runs
catalog-triage once on the stable arm (fake LLM script `catalog`), then reads the index's
search, filters, newest-run and ledger-spend columns and both agent pages over HTTP. Its
agents live in their own team so team-wide pages in other specs never see them.


### The fake Slack

`Fleet::Testing::FakeSlack::App` (`lib/fleet/testing/fake_slack.rb`) answers the Web API
methods Fleet calls (`chat.postMessage`, `chat.update`, `chat.postEphemeral`, `views.open`,
`usergroups.list`, `conversations.info`, `auth.test`) under `/api/`. `views.open` needs a
`trigger_id` and a modal `view` (parsed into the call log like `blocks`) and answers with
the view and an id `V<n>`. A `#name` channel
resolves to the stable id `C` + the upcased name (`#e2e-slack` is `CE2ESLACK`), and each
posted message gets the next `ts`. It records every call with its params (Block Kit
`blocks` parsed) and its response; `GET /_fake/calls` lists them, `POST /_fake/reset`
clears them, and `PUT /_fake/usergroups` sets the groups `@handle` approvers resolve to.

| Helper | What it does |
|---|---|
| `fake_slack.calls(method = nil)`, `fake_slack.wait_for(method) { \|params\| ... }` | Read what the processes sent to Slack; `wait_for` returns the first matching call. |
| `gateway.slack_event(envelope)`, `gateway.slack_interaction(payload)` | POST `/slack/events` (JSON) or `/slack/interactions` (the `payload` form field), signed with the stack's signing secret the way Slack signs. |

`spec/e2e/slack_spec.rb` with the `e2e-slack` agent covers an approval click, an
`ask_human` reply in a mention's thread, two `post_message` calls landing as two thread
messages, and an approval that names the credential the call would run with: the agent's
`notion__create_writeup` is a write, and its platform tool service's write binding is the
approval-gated `slack-deploy-token` (never leased, since the spec denies it), with View
details opening a modal. It deletes each run's `trigger_accepted` audit event before acting, since Slack
finds a run's workflow from the run row. `spec/e2e/appa_runtime_spec.rb` (with
`FLEET_E2E_APPA=1`) has the gateway post the approval it opens for the real runtime to the
`e2e-appa` agent's `#e2e-appa` channel, checks that the run waits durably
(`waiting_approval`, the remedy call already back from the sandbox as `awaiting_approval`),
and approves it with a click by `U_APPROVER`; it also denies one with a click, lets one
time out (the example shortens `approvals.timeout` to 4s in its copy of the agent), and
runs two authority waits at once to show local sandboxes sharing the relay port. No
example depends on how long the gateway holds a request: it answers every consult at once. Slack
user ids in specs are free-form (`U_APPROVER`); use fresh event ids and thread timestamps
per example, and send a `trigger_id` with a click that should open a modal.

### Subagents

`spec/e2e/subagents_spec.rb` deploys `e2e-sub-parent` and `e2e-sub-child` and drives
design §12 through the real workers: the parent fans out to two children (child workflows
`subagent:<run>_s1`, `_s2`), one child's `echo` waits for an approval the spec gives on the
child's run through the API, `await_subagents` returns both `finish` payloads, and Postgres
shows the lineage columns, the children's ledger rows under the root, and the parent's run
row and settled quota entry equal to the subtree's ledger total. A second example cancels
the parent while both children wait for approvals; the cancel reaches the children, which
stop with their own final turn. The fake LLM tells the runs apart by the task markers in the
children's first message (`Task: TASK-...`); the parent's first request comes first, so its
response is listed first. `spec/e2e/appa_runtime_spec.rb` (with `FLEET_E2E_APPA=1`) checks
the spawn against the real runtime: `e2e-appa` spawns `e2e-appa-child` (a fixture agent
beside it whose tools are a subset of its own, so the shared runtime's policy covers the
child), the runtime allows the spawn (it needs no trust: every session starts untrusted,
ADR-0012), and the child's own runtime blocks its first deploy until an approver decides
the request, which names the parent's trigger.

### The fake STS

`Fleet::Testing::FakeSts::App` (`lib/fleet/testing/fake_sts.rb`) answers STS
`AssumeRoleWithWebIdentity` (query protocol, XML), the call the brain makes for IRSA
(design §10, "Platform identity"). It accepts only the stack's token
(`E2E::IRSA::TOKEN`, the content of the token file) and an IAM role ARN, and issues fresh
credentials per call: access key `ASIAFAKE` + a 12-digit sequence number, expiring
`E2E::IRSA::DURATION_MS` (6 seconds) later. That is short on purpose: the brain refreshes
at half-life, so Bedrock runs in the suite refresh as they go. `GET /_fake/calls` lists
every call (`role_arn`, `role_session_name`, `status`, `access_key_id`, `issued_at_ms`,
`expires_at_ms`, or `error`), `PUT /_fake/config` with `{"duration_ms": N}` changes the
lifetime of later credentials, and `POST /_fake/reset` clears the log.

| Helper | What it does |
|---|---|
| `fake_sts.calls`, `fake_sts.issued(access_key_id)` | Every STS call since the stack started, and the call that issued a key. Combine with the fake LLM's recorded `authorization` to see which credentials signed a Converse request. |

The control worker's queue consumers use the same chain, so the log also holds calls with
session name `fleet-control-<host>` while any queue trigger is deployed; they refresh at
half-life like the brain's.

`spec/e2e/irsa_spec.rb` runs the `e2e-cache-bedrock` agent through IRSA, then holds a run
between its two Converse requests until the first credentials expire, so the second request
must be signed with refreshed ones.

### Queue triggers

`spec/e2e/queue_trigger_spec.rb` creates a queue with a dead-letter queue
(`maxReceiveCount: 1`) on the `sqs` service per example, copies `spec/e2e/agents/e2e-queue`
(or `e2e-queue-quota`, whose daily quota is below one run's `max_usd`) with a fresh name
and that queue's URL, deploys it, and sends messages with `aws-sdk-sqs`. Within two seconds
the control worker's consumer picks the trigger up. The examples check, in Postgres, the
accepted trigger event and the succeeded run for a message, the `duplicate_event` record
for a second message with the same `order_id` (no second run), the `invalid_message`
rejection for a body that is not JSON, and the `quota_exceeded` rejection; and, on the
queues, that the first three were deleted and the refused one stayed in flight and then
moved to the dead-letter queue. The visibility timeout is the 20-second floor, so the
dead-letter example takes about half a minute. The queue and agent helpers
(`deploy_queue_agent`, `send_message`, `wait_for_event`, `queue_counts`,
`wait_for_queue_empty`) live in `spec/e2e/support/queues.rb` (`E2E::Queues`).

### PagerDuty triggers

`spec/e2e/pagerduty_trigger_spec.rb` deploys `spec/e2e/agents/e2e-pagerduty` (one
`pagerduty` trigger on service `PF9KMXH`, signed with its own `pagerduty:e2e/e2e-pagerduty`
secret) and posts v3 deliveries built by `pagerduty_payload` with `gateway.pagerduty`, a
fresh incident id per example. It checks that a signed `incident.triggered` starts a run
whose first message carries the incident (number, title, urgency, priority, assignees,
details) with a `critical` `trigger_accepted` audit, and that the same event id sent again
answers 200 `duplicate` with no second run; that a wrong signature, and the shared
`pagerduty` secret for an agent with its own, answer 401 with nothing recorded; that
`pagey.ping` answers 200; that an incident on another service is recorded as ignored with
`service Search is not in services`; and that, with turn 1 held at the fake LLM's
`pd-first-turn` gate, `incident.acknowledged` and `incident.resolved` are signaled to the
workflow and the agent's next turn reads both notes. The last example fills the platform
daily cap as `quotas_spec.rb` does: low urgency answers 503 `quota_exceeded`, high
urgency starts as critical. The fake LLM script is `pagerduty`.

### Trigger restarts

`spec/e2e/trigger_restart_spec.rb` reproduces the gateway dying between claiming an
event's receipt and Temporal confirming the start (design §7.3 step 4): it writes the
`max_usd` reservation and then the pending run with its receipt through the registry store
exactly as `Ingress#admitted` does (`reserve_quota`, `admit_run`, with the receipt claimed a
minute ago, past the gateway's 30-second restart lease) and starts no workflow. The event id
is the one the gateway derives (`Gateway::QueueMessage.event` for a queue message). Then:

- an SQS message with the same key, picked up by the control worker's consumer, restarts the
  workflow for the original run id: the trigger event is recorded `restarted`, the run
  succeeds, the receipt's `consumed_at_ms` is set, there is still one run and one quota
  entry, the message is deleted, and a further copy is a plain `duplicate_event`;
- with the run and receipt backdated an hour, a `ReaperWorkflow` pass closes the pending run
  as orphaned and releases its receipt, so the redelivered message starts a fresh run and the
  closed one stays failed;
- two concurrent database-poller webhooks (`/webhooks/database`, signed with
  `Control::GatewayClient`) for the same event: exactly one answers 200 `restarted`, the other
  503 `start_in_progress` or a plain duplicate, and a later copy is a plain duplicate.

The fake LLM script is `trigger_restart` (queue and database runs answer once).

### Live investigation view

`spec/e2e/live_view_spec.rb` (design §17) reads `/ui/runs/:id/stream` the way a browser's
EventSource does, with a small SSE client in the spec (frames with `id:`, `Last-Event-ID`
on reconnect). The agent `spec/e2e/fixtures/live_view/agents/e2e-live` reports findings
twice and files an investigation write-up; it is built against a copy of the platform
catalog whose `notion` entry points at a probe MCP server in the spec process (no Notion
API, no credential), so the write-up's arguments can be read. The fake LLM script is built
in the spec; each run's first reply streams four characters at a time and pauses at a gate.

- Paused mid-reply, the client gets the first frames and disconnects; once the gate opens
  and the run finishes, a reconnect with the last id gets the rest: ids strictly increase
  across both connections, none repeats, the last is the table's last seq, and the text
  per attempt equals the transcript. Another team gets 403. The findings frame and the
  runs list show the second version (with history); the probe received `create_writeup`
  with the model's fields plus summary, impact, timeline, evidence, root cause and
  follow-ups from the findings.
- Paused mid-reply, the brain is killed and restarted. The model call is retried after
  the 30-second heartbeat timeout; the stream has `attempt_abandoned` for attempt `…:1`
  (its partial text a prefix of the reply) and the retry's `…:2.1` attempt, the text the
  browser would show is the reply once, and the transcript has one message per turn.
- The Rails server is killed while a client is connected; the run finishes while no server
  is up, and after the restart the client resumes from its last id and gets everything.

### Platform image

`spec/e2e/platform_image_spec.rb` runs the platform image
(`deploy/images/platform/Containerfile`, deploy/platform/README.md "Platform image") the
way the chart does. It is opt-in with `FLEET_E2E_IMAGE=1` because the first build takes a
few minutes; later builds reuse podman's layer cache. Without the flag the examples skip.

```sh
FLEET_E2E_IMAGE=1 SPEC=spec/e2e/platform_image_spec.rb bundle exec rake e2e
```

`E2E::PlatformImage` (`spec/e2e/support/platform_image.rb`) does the following:

1. It builds `localhost/fleet/platform:e2e` with `bin/rake image:build`, which is the
   operator's task (log in `tmp/e2e/<project>/logs/image-build.log`). The image stays
   after the run.
2. It creates its own database, `fleet_image`, on the compose Postgres and its own Temporal
   namespace, `fleet-image`, so the host processes of the shared stack never see its runs.
3. It runs the migrate command (`bin/rails db:migrate`) from the image against the empty
   database.
4. It starts the gateway (`bin/rails server -b 0.0.0.0 -p 3000`), `bin/fleet-brain` and
   `bin/fleet-control` as containers named `<project>-image-<role>`. Each runs with
   `--read-only`, a tmpfs `/tmp`, all capabilities dropped and `no-new-privileges`, as the
   image's own uid 1000, in `RAILS_ENV=production`. The containers join the compose
   network (`<project>_default`), so they reach `postgres`, `temporal` and `fake-llm` by
   service name. The gateway's port 3000 and each worker's health port 8081 are published on
   127.0.0.1.
5. It waits for `/healthz` on all three.

Control runs sandboxes in local mode, as child processes inside its own container (so
`bin/fleet-sandbox` from the same image, under `/tmp/fleet-sandboxes`). Bundles are built on
the host into `tmp/e2e/<project>/image-bundles`, which is mounted read-only at the same path
in the containers, so their `file://` URIs resolve. The brain gets the stack's generated
model config, mounted read-only.

The examples check the following:

- The image's user, entrypoint (tini), default command and OCI labels.
- That every role's root filesystem is read-only, its `/tmp` is writable and it runs as uid
  1000.
- The pinned kubectl.
- That the migrate command applied every migration in `db/migrate`.
- That `/healthz` answers on the gateway and on each worker's health port, with the worker's
  name.
- An API-triggered `e2e-echo` run through the image's gateway, brain, control and a local
  sandbox. The run must succeed in `fleet_image` with namespace `fleet-image`, a tool turn
  and two cost rows.

`with_registry` points ActiveRecord at `fleet_image` for a block, so `store`, `wait_for_run`,
`transcript` and `costs` read what the containers wrote. The containers are removed after
the file, and the database goes with the compose project.

### Traces and the SIEM

`Fleet::Testing::FakeOtlp::App` (`lib/fleet/testing/fake_otlp.rb`) is an OTLP/HTTP traces
receiver: `POST /v1/traces` takes the protobuf `ExportTraceServiceRequest` the Ruby exporter
sends (gzip or not), and `GET /_fake/spans[?trace_id=<hex>]` lists what arrived as JSON
(`service`, hex `trace_id`/`span_id`/`parent_span_id`, `name`, `kind`, `start_ns`, `end_ns`,
`status`, plain `attributes`, `links`). `Fleet::Testing::FakeSiem::App`
(`lib/fleet/testing/fake_siem.rb`) is an NDJSON collector at `POST /ingest`;
`PUT /_fake/mode {"status": 503}` makes it refuse every batch until `{"status": 200}`.

| Helper | What it does |
|---|---|
| `fake_otlp.spans(trace_id: nil)`, `fake_otlp.wait_for(message, trace_id:) { \|spans\| ... }` | Every span the processes exported, or one trace's; `wait_for` polls until the block answers truthy. |
| `fake_siem.events`, `fake_siem.refused`, `fake_siem.down!`, `fake_siem.up!` | The records the collector kept (oldest first) and how many batches it refused; take it down and bring it back. |
| `fake_finance.booked`, `fake_finance.deliveries`, `fake_finance.lose_replies!(n)`, `fake_finance.down!`, `fake_finance.up!` | The chargeback statements the finance intake booked (one per key) and every delivery with the status it got; lose the next n replies, refuse everything, accept again. |

`spec/e2e/observability_spec.rb` follows one `e2e-echo` run as a single connected trace
across the gateway, workflow, brain, control, sandbox and the scripts MCP server, checks the
GenAI attributes and cost on the chat spans against the ledger, and checks that no span
attribute holds a stack secret or any of the run's transcript. `spec/e2e/siem_spec.rb` runs
`e2e-approval` approved and denied and checks the SIEM gets each approval record and the
denial exactly once, then takes the collector down for a run and checks its records arrive,
once, after it comes back. Spans and SIEM records accumulate for the whole suite: filter by
run id or trace id.

### Catalog MCP servers

`E2E::ProbeMcpServer` (`spec/e2e/support/probe_mcp_server.rb`) serves streamable-HTTP MCP
servers from the spec process, one per name at `/<name>`, each with a `whoami` tool (or the tools `tools: { name => { tool => text } }` gives), and
records every request's server, JSON-RPC method, `Authorization` header and, for `tools/call`, the tool and arguments. Point an
agents-repo `tools/<name>/tool.yaml` `url` at `probes.url_for(name)` to see what the
sandbox's MCP client actually sends a catalog server. `spec/e2e/credential_binding_spec.rb`
copies `spec/e2e/fixtures/credential_binding` (a `tools/` directory and an agent) that way:
team catalog servers (ADR-0010) receive the leased value of the credential named for them.

`spec/e2e/taint_escalation_spec.rb` (design §16 "Taint escalation") copies
`spec/e2e/fixtures/taint` the same way. Its `e2e-taint` agent observes, with a
`taintprobe` server whose `fetch` lowers the run's trust and whose `deploy` needs trusted
data. Every run starts untrusted (ADR-0012), so the workflow raises an approval (decision
source `taint`) for every deploy: before any read it names the trigger alone; after a
fetch its Slack message and View details name the trigger and the fetch, and a click
approves or denies it. Its `e2e-taintcli` agent is the exit scenario's taint half in the
shell: a shell read (`echo`), then a shell write the YAML policy holds for approval
(`printf`), whose approval names the trigger and the read and names no credential (the
shell holds none, ADR-0011); a write with no prior read is still asked for, naming the
trigger, and denied. The full scenario with `kubernetes__rollout_undo` waits for the
kubernetes tool service. Both agents observe, so the spec runs with or without
`FLEET_E2E_APPA=1`; the enforcing side is `spec/e2e/appa_runtime_spec.rb`, whose
runtime-raised approval names the trigger too.

`spec/e2e/untrusted_start_spec.rb` (ADR-0012) copies `spec/e2e/fixtures/untrusted`: an
`e2e-untrusted` agent with api, alertmanager, pagerduty and queue triggers (the queue one
on a fresh ElasticMQ queue, kept only for the queue example) and the `appaprobe` server, and
its subagent `e2e-untrusted-child`. A run from each source starts untrusted (its
`taint.start` audit event names the source and event id), its turn-1 deploy waits for a
person whose request names the trigger, and it runs once approved; a turn-1 fetch runs
without one; a child's turn-1 deploy waits too, naming the parent's trigger. Without
`FLEET_E2E_APPA=1` both agents observe and `TaintGate` raises the approval; with it both
enforce, `appaprobe` has the contracts the shared runtime's policy holds, and the runtime
blocks the deploy and offers `fleet-approval`, which the scripted model executes.

### The local dev fleet

`spec/e2e/dev_fleet_spec.rb` drives the real `bin/dev up` (README "Run fleet locally")
through `E2E::DevFleet` (`spec/e2e/support/dev_fleet.rb`): its own compose project
(`fleet-dev-e2e-<hex>`, `compose.dev.yaml`) on free ports, with the fake LLM. It starts
`demo/hello` through `/api/runs` and from an SQS message (`bin/dev trigger sqs`), and the
triage example from an Alertmanager webhook (`bin/dev trigger alert`). It checks that the
runs succeeded in Postgres and that the UI pages (behind the generated password) and the
Temporal UI answer. After the suite it interrupts `bin/dev up` as Ctrl-C would and runs
`bin/dev reset`. The file is tagged `stack: false`: when only such files run, the harness
does not start the shared stack. The first run takes a few minutes; later runs take about a
minute and a half.

### Platform tool services

`spec/e2e/tool_services_spec.rb` (ADR-0011, design §9.2, §10; needs `FLEET_E2E_VAULT=1`)
copies `spec/e2e/fixtures/tool_services`. Its `e2e-toolsvc` agent calls `loki__query`: the
Rails `loki` mount resolves the sandbox's run-scoped bearer to the run, leases the run's kv
credential with the run's tool token, and the fake Loki sees that value and the agent's
pinned tenant. While the run is held on a fake LLM gate the spec checks, with Vault's
`sys/capabilities-accessor`, that the run token is denied the credential's path and the
tool token's record while the tool token may read the credential; that the mount refuses an
unknown bearer and serves one the spec minted for the run; and that the shell's `echo` saw
no `VAULT_TOKEN`, `FLEET_MCP_RUN_TOKEN` or credential. It also adds a database role to the
run's tool policy (as root, since no built tool service takes a dynamic credential yet) and
leases a user with the tool token. Once the run ends, the tool token's accessor is invalid,
Vault has dropped that user, the record and the three policies are gone, and the run's
bearers answer 401. Its `e2e-k8sns` agent's script is bound a kubernetes credential: the run
policy pins `kubernetes_namespace` to the credential's namespace, and dev Vault's kubernetes
engine asks the fake Kubernetes API for the token in that namespace.

The same file proves the two properties that keep the tool token and gated credentials
narrow:

- **The minting window.** A probe subclass of `Fleet::Control::Vault` tries, with the real
  run token while it still holds `fleet-mint-<run>`, to mint a token with another run's tool
  policy through its own role, through the other run's role, and through plain
  `auth/token/create`: Vault refuses all three and allows only its own role with its own
  policy. Mid-run the role `fleet-tool-<run>` is gone and the run token cannot mint at all.
- **Single-use approval tokens.** The `e2e-approvaltoken` agent's `notion__create_writeup`
  uses a gated `notion-rw` credential, and the fake Notion API (`FakeNotion`, `POST
  /v1/pages`, in `spec/e2e/support/tool_services.rb`) counts pages. The run asks for
  approval, the spec grants it, and the write-up is filed once with the leased token; the
  token row is consumed with that call's idempotency key and the audit has
  `approval.token_issued`. The spec then drives the mount directly with the run's bearer and
  tokens it issues as control does: the same token and idempotency key get the recorded
  result and no second page; the same token with another key is refused; a token is refused
  for another call id, other arguments or another tool, and is still unspent afterwards.

### AWS emulator

`spec/e2e/aws_emulator_spec.rb` (with `FLEET_E2E_AWS_EMULATOR=1 FLEET_E2E_VAULT=1`) runs the
`aws` tool service against [Floci](https://github.com/floci-io/floci) instead of the
hand-written fake:

```sh
FLEET_E2E_AWS_EMULATOR=1 FLEET_E2E_VAULT=1 SPEC=spec/e2e/aws_emulator_spec.rb bundle exec rake e2e
```

The image is `docker.io/floci/floci:2.3.0` pinned by its index digest (released 2026-10-15;
2.4.0 was under two weeks old when it was pinned): about 85 MB compressed, 251 MB unpacked,
and it starts in well under a second. Floci takes any non-empty keys without checking
signatures; a 12-digit access key id is the account it acts in, and STS sessions it issues
act in their role's account.

The spec seeds real resources in account `111122223333` through the AWS SDK
(`spec/e2e/support/aws_emulator_seed.rb`): two IAM roles, EC2 instances tagged `team`, an
Auto Scaling group, two CPUUtilization datapoints and an alarm in ALARM, an ELBv2 target
group with a registered target, an ECS cluster with two services and two RDS instances. Dev
Vault's AWS engine uses the seeding keys as its root keys and assumes the agent's two roles
at the emulator's STS, so the whole lease path is real: the mount's GetCallerIdentity and
every call are signed with the emulator's STS session keys. The run then:

- gates `set_desired_capacity` from turn 1; approved, the group's desired capacity changes
  in the emulator from 2 to 4;
- runs `cloudwatch_metrics` over the seeded datapoints, `cloudwatch_alarms`,
  `cloudtrail_events`, and `describe` for every kind, pinned to resources tagged
  `team=payments` (the other ECS service is counted as not shown);
- runs two approved writes through the generic `call`: EC2 RunInstances with nested tag
  specifications, which launches one instance carrying the ClientToken the server derived
  from the run and the tool call, and ECS RegisterTaskDefinition in snake_case, whose docker
  labels and log options (maps) arrive as maps.

While the run is held, the spec drives `call` reads through the mount across services and
parameter shapes: EC2 filters, CloudWatch GetMetricStatistics with an ISO 8601 and a
Unix-seconds timestamp, a three-deep GetMetricData query in snake_case, ECS, ELBv2 by ARN
with a list of targets, Auto Scaling and RDS, and an emulator error coming back with AWS's
own code (`InvalidInstanceID.NotFound`).

What Floci 2.3.0 does not cover, so this spec does not prove: AWS Health (the
`DescribeEvents` call, a list of maps, is built and sent, and the emulator answers
UnknownOperationException); CloudTrail LookupEvents (always empty, so `cloudtrail_events`
only proves the round trip); and ClientToken deduplication (Floci records RunInstances'
token but launches again on a repeat, so the spec checks the token, not a deduplicated
retry). [AWS Emulator](https://github.com/aws/aws-emulator) covers all three but publishes
no image; one built from its package is about 1.2 GB unpacked, serves HTTPS only with a
per-run certificate, and asks for 2 GiB of memory.

### Shell network

`spec/e2e/shell_network_spec.rb` (design §9.3) builds the sandbox image as
`localhost/fleet/sandbox-base:e2e-shellnet` and runs it with podman the way the pod does:
uid 1000, `--cap-drop=ALL`, `--read-only`, a tmpfs `/tmp` and `no-new-privileges`. Inside it
a `Fleet::Sandbox::Shell` in `isolated` mode runs `curl` against an HTTP server the spec
serves on the host (standing in for the gateway, at `host.containers.internal`), and the
worker process fetches the same URL with `Net::HTTP`. The curl must fail and see only `lo`
in `/proc/net/dev`, the worker's fetch must succeed, and the same command in `host` mode must
reach the server, so the failure is the namespace's. It is opt-in with
`FLEET_E2E_SANDBOX_IMAGE=1`, tagged `stack: false` (no shared stack), and removes its image
tag afterwards. It does not cover a cluster's seccomp profile, which can still refuse
`unshare` (deploy/platform/README.md).

```sh
FLEET_E2E_SANDBOX_IMAGE=1 SPEC=spec/e2e/shell_network_spec.rb bundle exec rake e2e
```

## Adding an e2e spec for your feature

1. **Agent.** Reuse `spec/e2e/agents/e2e-echo` (team `e2e`, one Ruby script tool
   `scripts__echo`, alertmanager/grafana/api triggers) or add a directory next to it with
   just what your feature needs. Run `bin/fleet validate spec/e2e/agents/<dir>` to check
   it. Keep agents free of real credentials and external MCP servers.
2. **Fixture.** Write `spec/e2e/fixtures/llm/<feature>.yaml`. Match on `contains` or
   `tool_result`, not `last_message`. Use `hold` when the spec must act mid-run.
3. **Spec.** Create `spec/e2e/<feature>_spec.rb`, tagged `:e2e`:

   ```ruby
   # typed: false
   # frozen_string_literal: true

   RSpec.describe "My feature end to end", :e2e do
     before { deploy_agent("e2e-echo") }

     it "does the thing through the real system" do
       fake_llm.load("my_feature")
       reply = gateway.start_run("e2e", "e2e-echo", { "text" => "hello" })
       expect(reply.status).to eq(202)

       outcome = wait_for_workflow(reply.body.fetch("workflow_id"))
       expect(outcome["status"]).to eq("succeeded")

       run_id = reply.body.fetch("run_id")
       expect(transcript(run_id).map(&:role)).to include("tool")
       expect(costs(run_id)).not_to be_empty
       expect(fake_llm.requests.first.dig("body", "tools").pluck("name")).to include("scripts__echo")
     end
   end
   ```

4. **New infrastructure.** If your feature needs another service, add it to
   `compose.e2e.yaml` with an empty-default host port (`"127.0.0.1:${FLEET_E2E_X_PORT:-}:N"`).
   Add it to `E2E::Stack::SERVICES` so its port is discovered, and pass its URL to the
   processes in `Stack#process_env`. Need a table in the source database? Create it in
   your spec through `source_db`.
5. **Rules.** Specs share one stack and run in file order, so use fresh ids (fingerprints,
   dedupe keys) per example and never depend on another spec's rows. Assert on what the
   processes wrote (Postgres, the fake's request log, the workflow result), not on
   in-process objects. Use integers in fixtures (token counts). Keep each example under
   about 30 seconds.
6. Run `bundle exec rake e2e`, then the default `bundle exec rake`. The e2e spec does not
   count toward coverage, so any new `lib/` code still needs unit specs.
