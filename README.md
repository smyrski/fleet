# Fleet

Fleet is an agent deployment platform. A team ships an operational AI agent by opening a pull
request containing an `agent.yaml`, an `agent.md`, optional `skill.md` files, and optional
Python or Ruby scripts. Fleet runs it durably on Temporal, in a read-only sandbox, with
short-lived Vault credentials, declared MCP tools, cost budgets, and controlled subagents.

Read [docs/design.md](docs/design.md) first. Decisions are recorded in [docs/adr](docs/adr).

## Layout

One Ruby application, one load path: components are namespaces under `lib/fleet/`
(`contracts`, `registry`, `schema`, `controller`, `gateway`, `workflows`, `brain`,
`control`, `sandbox`, `mcp`, `sdk`, `cli`) with entrypoints in `bin/`. Supporting
directories: `sdk/python` (script SDK), `schemas/` (published JSON Schema),
`sandbox/images/` (Containerfiles), `policies/`, `examples/`, `deploy/`, `spike/`, `docs/`.
See design doc §18.

## Status

Phases 1 to 3 are merged; `docs/design.md` §19 tracks what is left. To try the platform,
run it locally (next section).

## Run fleet locally

`bin/dev` brings up the whole platform on your machine: Postgres, Temporal (with its web
UI) and an SQS-compatible queue in podman (`compose.dev.yaml`, project `fleet-dev`), then the
Rails control plane and the brain and control workers as host processes with prefixed logs.
It migrates the database, deploys `examples/hello` and `examples/k8s-alert-triage` the way
the controller does on merge, and prints the URLs and the UI password. Do the "Local setup"
steps below first.

```sh
bin/dev up          # first run pulls images and builds the fake LLM; Ctrl-C stops the processes
bin/dev trigger hello '{"name":"you"}'   # in another terminal; also: trigger alert, trigger sqs
bin/dev down        # stop everything; data is kept
bin/dev reset       # stop and delete the data (Postgres, Temporal history)
bin/dev status | logs [rails|brain|control|<service>] | seed | env
```

| URL | What |
|---|---|
| http://127.0.0.1:53000/ui | Fleet UI: runs, approvals, catalog (`/ui/agents`), spend, chargeback (`/ui/chargeback`). HTTP Basic: any user name, the password `bin/dev up` prints |
| http://127.0.0.1:58233 | Temporal UI |
| http://127.0.0.1:53000 | Gateway: `/api/runs`, `/webhooks/*`, `/healthz` |
| 127.0.0.1:55432, :57233, :59324 | Postgres (`fleet`/`fleet`, db `fleet_dev`), Temporal frontend, ElasticMQ |

`eval "$(bin/dev env)"` exports `FLEET_GATEWAY_URL`, `FLEET_API_TOKEN`, `FLEET_UI_PASSWORD`,
`DATABASE_URL` and `TEMPORAL_ADDRESS`, so the `curl` and `bin/fleet agent status demo/hello`
commands the banner prints work as shown. The dev secrets (UI password, gateway tokens, Rails
secret key base) are generated on the first `up` into `tmp/dev/fleet-dev/secrets.json`, which
is git-ignored and survives `reset`.

The model is fake by default (`FLEET_DEV_LLM=fake`): a scripted provider
(`deploy/dev/fake_llm.yaml`) makes each example call its script tool and finish, so runs work
with no API keys. `FLEET_DEV_LLM=real bin/dev up` uses real providers with the keys in `.env`
(`cp .env.example .env`; `ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, `GEMINI_API_KEY`, or Bedrock's
`AWS_*`), handed to the brain only and never printed. Optional services, off by default:
`FLEET_DEV_VAULT=1` (dev Vault, root token `root`), `FLEET_DEV_APPA=1` (the pinned OpenAPPA
runtime, loaded with the triage example's policy), `FLEET_DEV_SOURCE_DB=1` (a Postgres for
database triggers on :55433). Every port is bound to 127.0.0.1 and can be moved with
`FLEET_DEV_<NAME>_PORT` (`RAILS`, `POSTGRES`, `TEMPORAL`, `TEMPORAL_UI`, `SQS`, `FAKE_LLM`,
`VAULT`, `APPA`, `SOURCE_DB`); `up` checks them first and names the variable to change when
another project holds one. Rails runs in `development` against the dev Postgres, so server
code reloads; restart `bin/dev up` for worker changes. Logs and bundles are under
`tmp/dev/fleet-dev/`. Sandboxes are local processes, as in the end-to-end suite; the triage
example's Loki, Notion, kubectl and GitHub tools have no backends locally, which the fake
scenario avoids.

## Local setup

Ruby is pinned in `.ruby-version` and managed with rbenv. Containers use Podman. The control
plane is a Rails app; the Temporal workers are separate processes that load it.

```sh
brew install rbenv ruby-build podman temporal yamllint actionlint
rbenv install "$(cat .ruby-version)"
bundle install
podman machine init && podman machine start
RAILS_ENV=test bin/rails db:prepare
```

Run the checks (RuboCop, Sorbet, RSpec at 100% line and branch coverage, YAML lint):

```sh
bundle exec rake
yamllint --strict . && actionlint
python3 -m unittest discover -s sdk/python -t sdk/python
```

Run the end-to-end suite with `bundle exec rake e2e`. It uses podman compose (Postgres,
Temporal, and a scripted fake LLM) and the real Rails server and workers. Every feature
adds a spec there; see [docs/e2e.md](docs/e2e.md).

## CLI

```sh
bin/fleet doctor [--probe]                  # local toolchain + cluster RuntimeClass discovery
bin/fleet validate <agent-dir> [--json]     # schema, references, policy, prompt, script schemas
bin/fleet bundle <agent-dir> --out <dir>    # content-addressed bundle: tar.gz, manifest.json, appa.toml
bin/fleet run --local --bundle <dir> --input '{"text": "..."}'   # run one agent on a local Temporal
bin/fleet test <agent-dir> [--case NAME] [--json]   # run tests/cases/*.yaml against fixtures (author guide §6)
```

`fleet test` starts its own throwaway Temporal dev server and runs the real workflow and
brain with a scripted fake model provider and the tools and approvers played by the case's
fixtures. For example: `bin/fleet test examples/k8s-alert-triage`. `--temporal`,
`--database-url` and `--fake-llm` point it at real infrastructure instead, as the
end-to-end suite does.

## Services

| Process | Entrypoint | Role |
|---|---|---|
| Control plane | `bin/rails server` | Registry, gateway (`/webhooks/*`, `/api/runs`, `/runs/*`), MCP servers at `/mcp/<name>` |
| Brain worker | `bin/fleet-brain` | LLM activities on task queue `brain` |
| Control worker | `bin/fleet-control` | Sandbox lifecycle, Vault, notifications, reaper on task queue `control` |
| Sandbox | `bin/fleet-sandbox` | Per-run tool execution on `sandbox-<run_id>`; runs inside the sandbox pod |

Configuration is by environment variable; see `deploy/platform/README.md`.

## Phase 0 spikes

```sh
temporal server start-dev            # in another terminal
bundle exec ruby spike/temporal/run.rb
cp .env.example .env                 # add provider keys
bundle exec ruby spike/llm/run.rb
```
