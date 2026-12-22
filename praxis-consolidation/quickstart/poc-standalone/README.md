# Standalone PoC demo — mock upstream only

> **PoC only · mock only · not a product.** This directory exercises the
> *proposed* standalone `praxis` CLI/server contract from
> [`DEMO-PLAN.md`](../../../../../DEMO-PLAN.md) against a **stdlib-Python mock
> upstream**. It is not a production installer or model server, and it does not
> mean the aspirational quickstart has shipped.
>
> The Rust CLI/server changes live in a separate AI worktree. Until compatible
> binaries are built with `GET /admin/v1/status` and client-supplied bootstrap
> support, only `./smoke-test.sh --mock-only` is expected to pass. The harness
> fails fast when the CLI/server is missing or too old; it never silently skips
> a requested runtime.
## What this demo proves
With a matching `praxis` CLI and `praxis-ai` server, the harness runs and
asserts a real local end-to-end flow:
- `praxis init` creates owner-only config, a typed seed, runtime state, and
  one-time secrets; the first `praxis run` initializes once and starts the
  real server. `praxis ready` uses authenticated `GET /admin/v1/status`;
  `praxis health` checks both loopback listeners. `praxis admin bootstrap`
  writes the first admin key to a `0600` file before any network call.
- Consumer keys are created, validated, listed, and used with both
  `Authorization: Bearer` and `x-api-key`. Buffered chat proves the model
  rewrite (`model-a-alias` → `provider/model-a`), provider-credential
  injection, and consumer-credential stripping at the mock. `stream:true` is
  rejected with `400 streaming_not_supported` before reaching it.
- A real host/container restart preserves keys, resources, revision, and audit
  history without re-running the seed. Revoking the consumer key makes
  validation return `valid:false` / `revoked` (exit `3`), both consumer
  endpoints return `401`, and `praxis audit list` finds the
  `api_key.revoke` allow event. Unsupported commands exit `2`.
- CLI output, logs, state, capture, HTTP bodies, and SQLite files are scanned
  for the exact secrets. Traps clean up children, containers, volumes, and
  temporary files.

See [REFERENCE.md](REFERENCE.md#narrated-flow) for the full step-by-step flow.

## Non-goals — read before quoting
This local, single-tenant, loopback-only harness does **not** provide real
provider calls/inference, TLS/public exposure/production hardening, streaming,
Responses/Conversations/guardrails/MCP, metering/budgets/quotas, tenant CRUD,
Kubernetes manifests/operators/CRDs, `praxis deploy`, HA, backup/restore,
upgrade/rollback, or release packaging. Core `:8080` is not the consumer API;
that API has its own loopback listener. Full non-goals and unsupported
commands: [REFERENCE.md](REFERENCE.md#non-goals-and-non-claims).

The larger [`getting-started.md`](../getting-started.md),
[`gateway-admin.md`](../gateway-admin.md), and [`agentic.md`](../agentic.md)
documents are **aspirational**; read [`gaps.md`](../gaps.md) before quoting
them as shipped behavior.

## Prerequisites
| Requirement | Needed for | Notes |
|---|---|---|
| Bash 3.2+ / Python 3.8+ | all scripts | macOS Bash is supported; Python is standard-library-only, no pip packages |
| git, Rust/cargo 1.96+, Go 1.27+ | `build-all.sh` | `rust-toolchain.toml` selects 1.96.0; a C toolchain/CMake may be needed; Go builds `shadow-adapter` |
| curl | manual API checks | The harness itself uses Python `urllib`, not curl |
| Docker or Podman | container build/demo only | Auto-detected; override with `CONTAINER_ENGINE=podman` or `docker` |
| Compatible `praxis` / `praxis-ai` or image | prebuilt modes | Only when not using `build-all.sh` |

## Run it
Run commands from this `poc-standalone/` directory. `run-demo.sh` and
`smoke-test.sh` source `.build/env.sh` automatically when it exists; explicit
environment values and flags take precedence.

### Fastest source-build path

```bash
./build-all.sh
./run-demo.sh --runtime host
```

This builds host binaries into `.build/bin/` and writes `.build/env.sh`.
Use `./build-all.sh --with-image` to also build `praxis-ai:demo`. See
[BUILD.md](BUILD.md) for forks, build options, caches, and manual commands.

### Prebuilt binaries (host)

```bash
./run-demo.sh --runtime host \
  --cli /path/to/praxis \
  --binary /path/to/praxis-ai

# Or via the environment:
PRAXIS_BIN=/path/to/praxis PRAXIS_AI_BIN=/path/to/praxis-ai \
  ./smoke-test.sh --mode host
```

### Container mode

```bash
# Build the image first (or supply a compatible prebuilt image):
./build-all.sh --with-image
./run-demo.sh --runtime container

# With an existing image/engine:
PRAXIS_IMAGE=praxis-ai:demo CONTAINER_ENGINE=podman \
  ./run-demo.sh --runtime container
```

Container mode **fails** if no runtime or usable image is available; it is not
a silent skip. Only admin/consumer ports are published, on `127.0.0.1` with
dynamic host ports. See [REFERENCE.md](REFERENCE.md#architecture).

### Harness-only and smoke tests

```bash
./smoke-test.sh --mock-only        # no Rust toolchain required
./smoke-test.sh --mode host        # default
./smoke-test.sh --mode container
./smoke-test.sh --mode all         # host then container
```

`--mock-only` validates `mock_upstream.py`, its process behavior, capture
booleans, file modes, and clean SIGTERM shutdown. `--timeout SECONDS` sets the
per-phase watchdog (default 240); `--keep` preserves smoke logs and demo
workspaces. Full options: [REFERENCE.md](REFERENCE.md#runtime-options).

## Where logs and artifacts go
| Output | Location |
|---|---|
| Build artifacts | `.build/bin/{praxis,praxis-ai,shadow-adapter}`, `.build/env.sh` (auto-sourced), `.build/src/`, `.build/cache/` |
| Container image | `praxis-ai:demo` with `./build-all.sh --with-image` |
| Demo workspace | Fresh `mktemp -d` (`/tmp/praxis-poc-demo.*`), removed on exit unless `--keep` |
| Gateway state / server logs | `$WORK/state/`; `$WORK/state/logs/{init.log,praxis-ai.log}` |
| Captures | `$WORK/out/` (CLI/HTTP/container evidence), `$WORK/mock.port`, `$WORK/mock-capture.jsonl` |
| Smoke-test phase logs | `/tmp/praxis-poc-smoke.*` (preserved with `--keep`) |

`--state-dir DIR` uses an explicit state directory and never removes it.
`--keep` preserves files for inspection but still stops processes and removes
containers/volumes; the workspace path is printed. See
[TROUBLESHOOTING.md](TROUBLESHOOTING.md#cleanup---keep-and-manual-recovery)
for inspection and recovery commands.

## Deeper documentation
| Document | Contents |
|---|---|
| [BUILD.md](BUILD.md) | Source vs. prebuilt artifacts, forks/refs, build options and outputs, low-memory image builds, manual build commands |
| [REFERENCE.md](REFERENCE.md) | Runtime flags, architecture, full narrated flow, state layout, CLI subset/rejected commands, security notes, limitations, sources |
| [TROUBLESHOOTING.md](TROUBLESHOOTING.md) | Failure behavior, log locations, cleanup/`--keep`, manual recovery, common failures |
