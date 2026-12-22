# Standalone PoC reference

Detailed reference for the [standalone PoC demo](README.md). For build
options see [BUILD.md](BUILD.md); for failures and recovery see
[TROUBLESHOOTING.md](TROUBLESHOOTING.md).

## Runtime options

`run-demo.sh` accepts the following options. `--mode` is an alias for
`--runtime`.

| Option | Meaning |
|---|---|
| `--runtime host\|container` | Topology (alias `--mode`); default `host` (env `DEMO_MODE`) |
| `--ai-worktree DIR` | AI source worktree for `--build` / debug binaries (env `PRAXIS_AI_WORKTREE`) |
| `--cli PATH` | `praxis` CLI (or `PRAXIS_BIN`) |
| `--binary PATH` | `praxis-ai` server for host mode (or `PRAXIS_AI_BIN`) |
| `--image IMAGE` | Container image (or `PRAXIS_IMAGE`, default `praxis-ai:demo`) |
| `--build` | Build required artifacts from `--ai-worktree` first |
| `--state-dir DIR` | Use an explicit state directory; the script will not delete it |
| `--keep` | Preserve the temporary workspace (not processes/volumes) |
| `--ci` | Non-interactive CI output (no prompts/color) |
| `-h`, `--help` | Show the script's own current help |

`smoke-test.sh` adds:

| Option | Meaning |
|---|---|
| `--mode host\|container\|all` | Runtime topology to exercise (default `host`) |
| `--mock-only` | Validate only the mock; no Rust CLI/server required |
| `--timeout SECONDS` | Smoke-test watchdog per phase (default 240; env `DEMO_SMOKE_TIMEOUT`) |
| `--keep` | Preserve smoke logs and demo workspaces (env `DEMO_KEEP=1`) |

Other environment variables:

| Variable | Meaning |
|---|---|
| `PRAXIS_POC_ENV` | Load a specific generated env file instead of `.build/env.sh` |
| `PRAXIS_POC_BUILD_DIR` | Use another build root for the automatic env file |
| `PRAXIS_IMAGE` | Image for container mode |
| `CONTAINER_ENGINE` | `podman` or `docker`; auto-detected when unset |
| `PRAXIS_CONFIG_DIR`, `PRAXIS_STATE_DIR` | Overridden by `run-demo.sh` to its temporary workspace |
| `DEMO_TIMEOUT` | `praxis run` readiness in seconds (default 60) |
| `DEMO_HTTP_TIMEOUT` | Per-request HTTP helper timeout in seconds (default 15) |
| `DEMO_KEEP` | `1` preserves the temporary workspace |
| `DEMO_UPSTREAM_HOST` | Override the host-gateway alias in container mode |

The scripts never use fixed gateway ports: `praxis init` selects free
loopback ports and the mock writes its own dynamic port to a `0600` file.

### Mock-only coverage

`./smoke-test.sh --mock-only` compiles/parses `mock_upstream.py`, runs its
in-process self-test, starts it as a real process on a dynamic port, checks
`/health`, chat, bad-token rejection, `404`, streaming rejection, capture
booleans, `0600` modes, and clean SIGTERM shutdown. It needs no Rust
CLI/server.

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
are not published. The CLI connects to the host-published dynamic ports;
the container-internal admin/consumer ports are `9201`/`9202`.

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
9. Buffered `POST /v1/chat/completions` is called with
   `model:model-a-alias`, `stream:false`. The response must contain
   `hello from mock upstream`; the capture must show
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

The CLI contract in [`DEMO-PLAN.md`](../../../../../DEMO-PLAN.md) also defines
`config set/use/delete-context`, `admin keys create/revoke`, `keys validate`
variants, and pagination/filter flags; the demo does not need to exercise all
of them.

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

The larger [`getting-started.md`](../getting-started.md),
[`gateway-admin.md`](../gateway-admin.md), and
[`agentic.md`](../agentic.md) documents are **aspirational**. Read
[`gaps.md`](../gaps.md) before quoting any of their commands as shipped
behavior. The only CLI surface this demo uses is the subset listed above.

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

## Source attribution

| Source | Used for |
|---|---|
| [`DEMO-PLAN.md`](../../../../../DEMO-PLAN.md) §§3, 6–10 | CLI contract, state layout, host/container lifecycle, demo requirements, secret checks |
| [`getting-started.md`](../getting-started.md), [`gateway-admin.md`](../gateway-admin.md), [`agentic.md`](../agentic.md) | Aspirational UX shape and commands that must be rejected, not claimed |
| [`gaps.md`](../gaps.md) | Confirmation that the consolidated CLI/readiness surface is aspirational |
| [praxis-proxy/ai](https://github.com/praxis-proxy/ai) | Target server/CLI implementation and PoC consumer/admin behavior |
| [spare-notes design repository](https://github.com/danielezonca/spare-notes) | Original quickstart design source |

**Fact vs. intent:** the scripts, mock, assertions, cleanup, and leak checks
in this directory are implemented here. The `praxis` CLI/server behavior they
invoke is the contract specified in `DEMO-PLAN.md`; it is only real once the
corresponding AI worktree changes are built. The aspirational quickstart and
Kubernetes features remain proposals and are explicitly not claimed.