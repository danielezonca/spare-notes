# Standalone PoC demo — mock upstream only

> **Status: PoC-only test harness.** This directory exercises the *proposed*
> standalone `praxis` CLI/server contract from
> [`DEMO-PLAN.md`](../../../../../DEMO-PLAN.md) against a **stdlib-Python mock
> upstream**. It is not a production installer, not a model server, and not a
> claim that the aspirational quickstart has shipped.
>
> The Rust CLI/server changes are implemented in a separate AI worktree. Until
> those binaries are built and contain the planned `/admin/v1/status` and
> client-supplied bootstrap support, only `./smoke-test.sh --mock-only` is
> expected to pass. The harness fails fast when the CLI/server is missing or
> too old; it never silently skips a requested runtime.

## What this demo proves

When the matching `praxis` CLI and `praxis-ai` server are available, the
harness runs a real end-to-end flow:

- `praxis init` generates owner-only config, a typed resource seed, runtime
  state, and one-time bootstrap/upstream secrets.
- `praxis run` performs one-shot resource initialization on the first run and
  starts the real server (host child process or container).
- `praxis ready` uses authenticated `GET /admin/v1/status`; `praxis health`
  checks reachability of both loopback listeners.
- `praxis admin bootstrap` creates the first admin key locally, writes it to a
  `0600` file before any network call, and the CLI context switches to it.
- Consumer keys are created to a `0600` file, validated, listed, and used
  against `GET /v1/models` with both `Authorization: Bearer` and `x-api-key`.
- A buffered `POST /v1/chat/completions` request through the consumer listener
  reaches the mock. The capture proves the model was rewritten from
  `model-a-alias` to `provider/model-a`, the provider credential was injected,
  and consumer credentials were stripped.
- `stream:true` is rejected with `400 streaming_not_supported` before it can
  reach the mock.
- A real restart (verified host PID or container stop/start) preserves admin
  keys, consumer keys, resources, revision, and audit history without re-running
  the one-shot seed.
- Revoking the consumer key makes validation return `valid:false` / `revoked`
  (exit `3`) and both consumer endpoints return `401`. An
  `api_key.revoke` allow event is found through `praxis audit list`.
- Explicitly unsupported aspirational commands (`models register`,
  `subscriptions create`, `tenants`, `deploy`, `--owner`, `--expires-in`,
  `--token-limit`) are rejected with exit `2`.
- CLI output, logs, generated state, the mock capture, HTTP bodies, and SQLite
  files are scanned for the exact bootstrap/admin/consumer/upstream secrets.
- Traps stop children, remove the demo container and named volume, and remove
  temporary directories.

## Non-goals and non-claims

This harness deliberately does **not** provide or claim:

- real provider calls, real model inference, TLS, public exposure, or
  production hardening;
- streaming, Responses, Conversations, guardrails, MCP, metering, budgets,
  quotas/token QoS, tenant CRUD, Kubernetes manifests, operators, CRDs, or
  `praxis deploy`;
- `praxis models register`, `praxis subscriptions create`,
  `keys create --owner`, `keys create --expires-in`, or
  `subscriptions create --token-limit`;
- multi-tenancy, HA, backup/restore, upgrade/rollback, or release packaging;
- that core `:8080` serves the consumer API. It does not in this PoC; the
  consumer API is on its own loopback listener.

The larger [`getting-started.md`](../getting-started.md) and
[`gateway-admin.md`](../gateway-admin.md) documents are **aspirational**. Read
[`gaps.md`](../gaps.md) before quoting any of their commands as shipped
behavior. The only CLI surface this demo uses is the subset listed below.

## Source builds vs. prebuilt binaries

The demo supports two explicitly different ways to supply its runtime
artifacts:

| Mode | How artifacts are supplied | When to use it |
|---|---|---|
| **Source build** | `./build-all.sh` builds the fork branches into `.build/` and writes `.build/env.sh` | Default PoC path; reproducible from source |
| **Prebuilt binaries/image** | Set `PRAXIS_BIN` / `PRAXIS_AI_BIN` / `PRAXIS_IMAGE`, or pass `--cli` / `--binary` / `--image` | You already built or received compatible artifacts |

`run-demo.sh` and `smoke-test.sh` **source `.build/env.sh` automatically**
when it exists. Caller-provided `PRAXIS_BIN`, `PRAXIS_AI_BIN`,
`SHADOW_ADAPTER_BIN`, and `PRAXIS_IMAGE` values take precedence, as do the
`--cli`, `--binary`, and `--image` flags. Set `PRAXIS_POC_ENV` to load a
different env file, or `PRAXIS_POC_BUILD_DIR` to use another build root.

The shadow-adapter binary is built for the companion MaaS mapping work; the
standalone demo itself does not invoke it.

## Prerequisites

| Requirement | Needed for | Notes |
|---|---|---|
| Bash 3.2+ | all scripts | macOS system Bash is supported |
| Python 3.8+ | mock and smoke checks | Standard library only; no pip packages |
| git | `build-all.sh` | Clones/updates private checkouts under `.build/src` |
| Rust/cargo 1.96+ | `build-all.sh` | `rust-toolchain.toml` selects 1.96.0; native dependencies may need a C toolchain/CMake |
| Go 1.27+ | `build-all.sh` | Builds `cmd/shadow-adapter` from `maas-controller/` |
| curl | manual API checks and troubleshooting | The harness itself uses Python `urllib`, not curl |
| Docker or Podman | **optional** container build/demo only | Auto-detected; `CONTAINER_ENGINE=podman` or `docker` |
| Prebuilt `praxis` / `praxis-ai` | prebuilt host mode | Only when not using `build-all.sh` |
| Compatible image | prebuilt container mode | Only when not using `build-all.sh --with-image` |

### Default source forks

| Component | Fork | Branch | Built artifact / check |
|---|---|---|---|
| AI CLI + server | <https://github.com/danielezonca/ai.git> | `poc/standalone-cli` | `praxis`, `praxis-ai` with `full,store-sqlite` |
| Core identity seam | <https://github.com/danielezonca/praxis.git> | `poc/identity` | Build/test `praxis-proxy-filter` authenticated-identity seam; no runtime artifact |
| Shadow adapter | <https://github.com/danielezonca/models-as-a-service.git> | `poc/shadow-adapter` | `shadow-adapter` |

All three URLs and refs are overridable with `--ai-repo/--ai-ref`,
`--praxis-repo/--praxis-ref`, and `--maas-repo/--maas-ref` (or the matching
`PRAXIS_POC_*` environment variables). Local repository paths are valid
overrides for offline builds:

```bash
./build-all.sh \
  --ai-repo /path/to/ai --ai-ref poc/standalone-cli \
  --praxis-repo /path/to/praxis --praxis-ref poc/identity \
  --maas-repo /path/to/models-as-a-service --maas-ref poc/shadow-adapter
```

### Build all artifacts

```bash
./build-all.sh                 # host binaries; no container image
./build-all.sh --with-image    # also build praxis-ai:demo
```

On a memory-constrained builder, the Containerfile's release LTO link can be
OOM-killed. Retry with a lower-memory release profile:

```bash
PRAXIS_IMAGE_BUILD_ARGS='--build-arg CARGO_PROFILE_RELEASE_LTO=false' \
  ./build-all.sh --with-image
```

The default build root is `.build/` (gitignored):

| Output | Location |
|---|---|
| Private source checkouts | `.build/src/{ai,praxis,maas}` |
| `praxis` CLI | `.build/bin/praxis` |
| `praxis-ai` server | `.build/bin/praxis-ai` |
| `shadow-adapter` | `.build/bin/shadow-adapter` |
| Generated environment | `.build/env.sh` |
| Cargo caches (unless `CARGO_TARGET_DIR` is set) | `.build/cache/` |
| Container image (only with `--with-image`) | `praxis-ai:demo` |

Use `--work-dir` / `--cache-dir` to relocate build state, `CARGO_TARGET_DIR`
to reuse an existing Cargo target cache, and `PRAXIS_CARGO_TARGET_DIR` to
reuse a separate cache for the core identity test. See `./build-all.sh
--help` for the complete interface.

Equivalent manual build commands are:

```bash
# AI CLI and server
cd /path/to/ai
cargo build -p praxis-ai-cli
cargo build -p praxis-ai-proxy --no-default-features \
  --features full,store-sqlite

# Core identity seam (build/test only; no demo runtime artifact)
cd /path/to/praxis
cargo test -p praxis-proxy-filter --test authenticated_identity

# Shadow adapter
cd /path/to/models-as-a-service/maas-controller
go build -o /path/to/shadow-adapter ./cmd/shadow-adapter

# Optional container image (runtime image contains only praxis-ai)
cd /path/to/ai
podman build \
  --build-arg PRAXIS_AI_FEATURES=full,store-sqlite \
  -t praxis-ai:demo \
  -f Containerfile .
```

With prebuilt binaries, point the demo at them explicitly:

```bash
./run-demo.sh --runtime host \
  --cli /path/to/praxis \
  --binary /path/to/praxis-ai

# Or via the environment:
PRAXIS_BIN=/path/to/praxis PRAXIS_AI_BIN=/path/to/praxis-ai \
  ./smoke-test.sh --mode host
```

`--ai-worktree` still enables `target/debug` lookup and `--build` runs the AI
build before starting the demo; `build-all.sh` is the preferred path when all
three source branches are needed.

## Quickstart

### Harness only (no Rust toolchain required)

```bash
./smoke-test.sh --mock-only
```

This compiles/parses `mock_upstream.py`, runs its in-process self-test, starts
it as a real process on a dynamic port, checks `/health`, chat, bad-token
rejection, `404`, streaming rejection, capture booleans, `0600` modes, and
clean SIGTERM shutdown.

### Host mode (default)

```bash
./smoke-test.sh --mode host
```

Or run the narrated harness directly with explicit binaries:

```bash
./run-demo.sh --runtime host \
  --cli /path/to/praxis \
  --binary /path/to/praxis-ai
```

Or build first:

```bash
./run-demo.sh --runtime host --ai-worktree /path/to/ai-worktree --build
```

### Container mode

```bash
PRAXIS_IMAGE=praxis-ai:demo CONTAINER_ENGINE=podman \
  ./smoke-test.sh --mode container
```

Container mode **fails** if no runtime or usable image is available; it is not
a silent skip. `--mode all` runs host and container sequentially and reports
both results.

### Useful options

| Option | Meaning |
|---|---|
| `--runtime host\|container` | Topology (alias `--mode`); default `host` |
| `--ai-worktree DIR` | AI source worktree for `--build` / debug binaries |
| `--cli PATH` | `praxis` CLI (or `PRAXIS_BIN`) |
| `--binary PATH` | `praxis-ai` server for host mode (or `PRAXIS_AI_BIN`) |
| `--image IMAGE` | Container image (or `PRAXIS_IMAGE`, default `praxis-ai:demo`) |
| `--build` | Build required artifacts from `--ai-worktree` first |
| `--state-dir DIR` | Use an explicit state directory; the script will not delete it |
| `--keep` | Preserve the temporary workspace (not processes/volumes) |
| `--ci` | Non-interactive CI output |
| `--timeout SECONDS` | Smoke-test watchdog per phase (default 240) |

`DEMO_TIMEOUT` controls `praxis run` readiness (default 60 seconds).
`DEMO_HTTP_TIMEOUT` is reserved for the HTTP helper (default 15 seconds).

## Architecture

Both modes use loopback-only HTTP and temporary state. The mock listens on a
kernel-assigned port and writes it to a `0600` port file. `praxis init` is
called with `--admin-port 0 --consumer-port 0`; the selected ports are read
from `praxis run --json` and `runtime.json`, never hard-coded.

```text
host mode
---------
  praxis CLI (host)                 mock_upstream.py
  init / run / ready / health       127.0.0.1:<dynamic>
  keys / models / audit                    ^
          |                                | provider Bearer token
          v                                | injected; consumer key stripped
  praxis-ai child (host)  -----------------+------------------+
  admin    127.0.0.1:<dynamic>                                |
  consumer 127.0.0.1:<dynamic>   SQLite under temp state      |
  core/metrics loopback only     (core :8080 is NOT the API)   |
                                                              v
                                                  capture.jsonl (booleans only)

container mode
--------------
  praxis CLI (host)        one-shot init container       server container
          |                 (stdin tar: config/seed/      (named volume only;
          |                  provider/bootstrap on        no seed/bootstrap;
          |                  first run)                    loopback-published
          v                         |                      admin/consumer)
  mock_upstream.py  <---------------+----------------------+
  0.0.0.0:<dynamic>          host-gateway alias
```

In container mode the serving container has exactly one mount (the named
volume), publishes only `127.0.0.1:<admin>:9201` and
`127.0.0.1:<consumer>:9202`, and receives no seed or bootstrap-token mount.
The demo inspects the container to enforce this. The core listener and metrics
are not published.

## Narrated flow

The script performs these steps, capturing every CLI invocation under the
temporary `out/` directory:

1. Create a `mktemp -d` workspace with `umask 077`; point
   `PRAXIS_CONFIG_DIR`, `PRAXIS_STATE_DIR`, and `--state-dir` into it.
2. Generate the provider token into `upstream-token.input` with Python
   `secrets`, start `mock_upstream.py`, and wait for its port file and
   `/health`.
3. `praxis init demo --mode host|container ...` with the mock host/port, the
   input token file, `--admin-port 0 --consumer-port 0`, and the host binary or
   container image.
4. `praxis run --json`, then `praxis ready --json` and `praxis health --json`.
   Pre-bootstrap status must be `ready:true`, `hydration:"ready"`, numeric
   revision, `bootstrapped:false`, `bootstrap_available:true`.
5. `praxis admin bootstrap --name demo-admin`. The admin key is read from
   `$STATE_DIR/credentials/admin.key` (mode `0600`), never from stdout.
   `praxis ready` is repeated to prove the context switched to the admin key.
6. `praxis keys create --username alice --group ml --subscription
   ns/demo-subscription --id demokey --output <file> --json`, then
   `keys validate` and `keys list`. The key is read from its `0600` file, not
   from JSON.
7. `praxis models list --json` and `subscriptions list --json` verify the
   seeded `ns/demo-model` and `ns/demo-subscription`.
8. Consumer `GET /v1/models` is called with the key read from the file, using
   both `Authorization: Bearer` and `x-api-key`. The response must contain
   `model-a` with `ready:true`.
9. Buffered chat is called with `model:model-a-alias`, `stream:false`. The
   response must contain `hello from mock upstream`; the capture must show
   `model:"provider/model-a"`, `upstream_credential_ok:true`, and both
   consumer-credential booleans `false`.
10. `stream:true` must return `400 streaming_not_supported`, and the capture
    line count must not change.
11. Restart: host mode reads `run/praxis-ai.pid`, verifies the recorded
    process-start/state/instance identity, sends SIGTERM to exactly that PID,
    and runs `praxis run` again. Container mode runs
    `<engine> stop <recorded-name>` and then `praxis run` without deleting the
    volume. Readiness, admin keys, consumer keys, models, and chat must still
    work. A third `run` must report `already_running:true` without a duplicate.
12. `praxis keys revoke demokey`; validation must exit `3` with
    `valid:false`/`reason:"revoked"`; consumer models and chat must return
    `401`; `praxis audit list --action api_key.revoke --json` must contain an
    allow event for `demokey`.
13. Unsupported commands must exit `2`.
14. Permission and secret-leak checks run, then cleanup.

To use a one-time key without printing it:

```bash
# admin key (path printed by the demo when --keep is used)
IFS= read -r admin_key < "$STATE_DIR/credentials/admin.key"

# consumer key passed to --output
IFS= read -r consumer_key < /path/to/demokey.key
```

## State and context layout

The default workspace is a fresh `mktemp -d` directory. The CLI is never
allowed to use the caller's real `~/.config/praxis` or `~/.local/state/praxis`.

```text
$WORK/                              # 0700, removed unless --keep
├── config/                         # PRAXIS_CONFIG_DIR (0700)
│   └── config.yaml                 # context, credential paths only (0600)
├── state-root/                     # PRAXIS_STATE_DIR (0700)
├── state/                          # --state-dir (0700)
│   ├── runtime.json                # ports, mode, runtime id (0600)
│   ├── initialized.json            # one-shot init marker (0600)
│   ├── config/praxis.yaml          # generated core config (0600)
│   ├── init/resources.yaml         # typed ResourceSet seed (0600)
│   ├── secrets/
│   │   ├── bootstrap-token         # 0600
│   │   └── upstream-token          # 0600
│   ├── credentials/
│   │   ├── admin.key               # 0600, written before bootstrap POST
│   │   └── <key-id>.key            # if created there
│   ├── data/resources.db           # SQLite resource store
│   ├── run/praxis-ai.pid           # host mode, identity-bearing PID record
│   └── logs/{init.log,praxis-ai.log}
├── credentials/demokey.key         # demo --output (0600)
├── upstream-token.input            # demo input token (0600)
├── mock.port                       # dynamic mock port (0600)
├── mock-capture.jsonl              # credential booleans, no raw headers (0600)
├── out/                            # CLI stdout/stderr, HTTP bodies, inspect
└── py/                             # generated assertion helpers
```

Secret values are expected only in the input token file and managed
`secrets/`/`credentials/` files. Context, runtime, seed, logs, audit output,
the mock capture, and SQLite are scanned for them.

## Security notes

- Loopback only. `http://` contexts must use loopback IP literals. Container
  ports are published on `127.0.0.1`, not `0.0.0.0`.
- No real provider is contacted. The mock's capture records credential-check
  booleans, never the `Authorization` or `x-api-key` values.
- The serving container has no seed/bootstrap mount and no host secret bind.
  The demo inspects mounts, published ports, environment, and command line.
- One-time keys go to `0600` files, not stdout/stderr/JSON. `--json` never
  adds secret material.
- `health` is reachability, not readiness: a consumer `401` proves the
  listener is reachable, while `ready` requires authenticated
  `GET /admin/v1/status` with `ready:true`.
- The mock compares the upstream token in memory. Its capture and logs are
  scanned for the token and for consumer keys.
- File modes are checked with Python `stat` (`600` files, `700` directories),
  so macOS and Linux behave the same.

## Cleanup, `--keep`, and manual recovery

`run-demo.sh` installs EXIT/INT/TERM/HUP traps. Cleanup:

1. stops the mock child;
2. stops the host server only after re-verifying the identity-bearing PID
   record (never `kill "$(cat ...)"` blindly);
3. removes the demo container and its named volume in container mode;
4. removes the temporary workspace unless `--keep` is set.

`--keep` preserves files for inspection but still stops processes and removes
containers/volumes. An explicit `--state-dir` is never removed. On failure the
script prints the capture/log locations and suggests `--keep`; without
`--keep` the temporary workspace is removed as usual.

With `--keep`, the workspace path is printed. Useful inspection commands:

```bash
export PRAXIS_CONFIG_DIR=/path/to/workspace/config
export PRAXIS_STATE_DIR=/path/to/workspace/state-root

praxis --config-dir "$PRAXIS_CONFIG_DIR" config get-contexts
praxis --config-dir "$PRAXIS_CONFIG_DIR" ready
praxis --config-dir "$PRAXIS_CONFIG_DIR" health
praxis --config-dir "$PRAXIS_CONFIG_DIR" audit list --json
praxis --config-dir "$PRAXIS_CONFIG_DIR" keys list --json

# Host: inspect the identity-bearing PID record without killing it.
python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["pid"])' \
  /path/to/workspace/state/run/praxis-ai.pid
ps -p <pid> -o pid,lstart,command

# Host: stop only after the same identity verification used by the demo.
python3 /path/to/workspace/py/verified_stop.py \
  /path/to/workspace/state/run/praxis-ai.pid \
  /path/to/workspace/state tenant-a gateway-a

# Container: inspect/stop/remove the recorded objects.
podman ps -a
podman logs <recorded-name>
podman inspect <recorded-name>
podman stop <recorded-name>
podman rm <recorded-name>
podman volume rm <recorded-volume>
```

There is no `praxis stop` command in this cut. Do not invent one and do not
signal a PID that fails the identity check.

## Supported CLI subset used here

| Command | Demo use |
|---|---|
| `praxis version` | CLI availability |
| `praxis config current-context` / `get-contexts` | Context selection and metadata/leak checks |
| `praxis init` | Temp config, typed seed, runtime state, secrets |
| `praxis run` | One-shot init + host/container start, readiness, adoption |
| `praxis ready` / `health` | Semantic readiness vs. listener reachability |
| `praxis admin bootstrap` | First admin key, local `0600` custody |
| `praxis admin keys list` | Admin key persistence |
| `praxis keys create/list/validate/revoke` | Consumer key lifecycle |
| `praxis models list` | Admin resource catalog |
| `praxis subscriptions list` | Admin subscription catalog |
| `praxis audit list --action api_key.revoke` | Revoke audit evidence |

The CLI contract in `DEMO-PLAN.md` also defines `config
set/use/delete-context`, `admin keys create/revoke`, `keys validate` variants,
and pagination/filter flags; the demo does not need to exercise all of them.

Explicitly rejected by this cut (the demo asserts exit `2`):

| Rejected input | Supported path |
|---|---|
| `keys create --owner ...` | `--username`, repeated `--group`, required `--subscription` |
| `keys create --expires-in 90d` | Absolute `--expires-at <RFC3339>` |
| `subscriptions create ... --token-limit ...` | `subscriptions list` only; seed/admin REST owns provisioning |
| `models register ...` | `models list` only; seed/admin REST owns provisioning |
| `tenants ...` | One configured tenant per instance |
| `metering`, `budget`, `quota`, `guardrails`, `mcp`, `deploy` | Not implemented |
| `init --agentic`, `run -c <file>` | Not implemented; use generated state |

## Limitations

- This is a local, single-tenant, loopback-only demonstration. It says nothing
  about production sizing, availability, upgrades, or public exposure.
- The mock returns a fixed marker and usage. It does not validate model
  semantics, tokenization, streaming, or provider-specific behavior.
- The capture proves header/model handling, not cryptographic provider
  authentication. A real provider integration is out of scope.
- Container volume internals are not mounted into the host for inspection;
  the demo verifies the serving container's single mount and the absence of
  seed/bootstrap references, plus host-side files.
- The demo is idempotent only by using a fresh temporary context/state/volume
  per run. It intentionally does not reuse fixed ports, names, or directories.
- Host PID verification supports the documented identity record (state/config
  paths, tenant/instance, runtime id, process-start identity). An incompatible
  future PID-record format fails closed rather than risking a wrong kill.

## Troubleshooting

| Symptom | Likely cause / action |
|---|---|
| `praxis CLI not found` | Build the CLI, or pass `--cli`, `--ai-worktree`, or `--build`. This docs worktree does not contain Rust binaries. |
| `praxis-ai binary not found` | Build the server with `store-sqlite`, or pass `--binary`. |
| `ready` fails with HTTP 404/405 | The server predates `GET /admin/v1/status`. Rebuild from the updated AI worktree. |
| Consumer model lacks `ready` | The server has the old model serializer. Rebuild. |
| Bootstrap returns an unexpected shape | The server lacks client-supplied `key_id`/`key_hash` bootstrap support. Rebuild; do not fall back to printing a server-generated key. |
| `praxis run` times out | Inspect `$STATE_DIR/logs/praxis-ai.log` and the CLI captures under `out/`. Re-run with `--keep` and a larger `DEMO_TIMEOUT`. |
| Dynamic port collision | Re-run with a fresh temporary state. The CLI records ports and fails rather than silently changing them. |
| Container chat cannot reach the mock | The mock binds `0.0.0.0` in container mode. Check the runtime host-gateway alias (`host.docker.internal` / `host.containers.internal`), firewall, and that the CLI emitted `--add-host` where required. Try `--runtime host` to isolate the issue. |
| Container image missing `store-sqlite`/status | Rebuild with `--build-arg PRAXIS_AI_FEATURES=full,openai-all,store-sqlite` from the updated tree. |
| Container mode fails with no runtime/image | Intentional. Install Docker/Podman, build/tag the image, or set `PRAXIS_IMAGE`; container mode is not skipped. |
| Secret-leak assertion fails | Treat it as a real failure. Re-run with `--keep`, inspect only the named file locally, and do not paste captures into public issues. |
| Unsupported command was accepted | The CLI is too permissive or too old. The smoke test must fail. |
| `mock-only` passes but host fails | The Python harness is healthy; the Rust CLI/server is missing or does not yet implement the planned contract. |

## Source attribution

| Source | Used for |
|---|---|
| [`DEMO-PLAN.md`](../../../../../DEMO-PLAN.md) §§3, 6–10 | CLI contract, state layout, host/container lifecycle, demo requirements, secret checks |
| [`getting-started.md`](../getting-started.md), [`gateway-admin.md`](../gateway-admin.md) | Aspirational UX shape and commands that must be rejected, not claimed |
| [`gaps.md`](../gaps.md) | Confirmation that the consolidated CLI/readiness surface is aspirational |
| [praxis-proxy/ai](https://github.com/praxis-proxy/ai) | Target server/CLI implementation and PoC consumer/admin behavior |
| [spare-notes design repository](https://github.com/danielezonca/spare-notes) | Original quickstart design source |

**Fact vs. intent:** the scripts, mock, assertions, cleanup, and leak checks in
this directory are implemented here. The `praxis` CLI/server behavior they
invoke is the contract specified in `DEMO-PLAN.md`; it is only real once the
corresponding AI worktree changes are built. The aspirational quickstart and
Kubernetes features remain proposals and are explicitly not claimed.
