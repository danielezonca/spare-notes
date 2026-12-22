# Building the standalone PoC artifacts

This page covers the two ways to supply runtime artifacts for the
[standalone PoC demo](README.md): build them from the PoC source branches, or
point the harness at compatible prebuilt binaries/images. For the shortest
path, see [README.md](README.md#run-it).

## Source builds vs. prebuilt artifacts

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

## Default source forks

`build-all.sh` clones/updates private checkouts; it does not modify the
caller's worktrees or canonical clones.

| Component | Fork | Branch | Built artifact / check |
|---|---|---|---|
| AI CLI + server | <https://github.com/danielezonca/ai.git> | `poc/standalone-cli` | `praxis`, `praxis-ai` with `full,store-sqlite` |
| Core identity seam | <https://github.com/danielezonca/praxis.git> | `poc/identity` | Build/test `praxis-proxy-filter` authenticated-identity seam; no runtime artifact |
| Shadow adapter | <https://github.com/danielezonca/models-as-a-service.git> | `poc/shadow-adapter` | `shadow-adapter` from `maas-controller/cmd/shadow-adapter` |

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

## Build all artifacts

```bash
./build-all.sh                 # host binaries; no container image
./build-all.sh --with-image    # also build praxis-ai:demo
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

`build-all.sh` is safe to rerun: it writes `env.sh` atomically and replaces
copied binaries only after successful builds. The image tag is written to
`env.sh` only when `--with-image` is used.

### Build options and environment

| Option / variable | Meaning |
|---|---|
| `--ai-repo`, `--ai-ref` | AI source and ref (`PRAXIS_POC_AI_REPO`, `PRAXIS_POC_AI_REF`) |
| `--praxis-repo`, `--praxis-ref` | Core source and ref (`PRAXIS_POC_PRAXIS_REPO`, `PRAXIS_POC_PRAXIS_REF`) |
| `--maas-repo`, `--maas-ref` | MaaS source and ref (`PRAXIS_POC_MAAS_REPO`, `PRAXIS_POC_MAAS_REF`) |
| `--work-dir DIR` | Private checkouts, binaries, and `env.sh` (`PRAXIS_POC_BUILD_DIR`; default `.build/`) |
| `--cache-dir DIR` | Cargo target/cache root (`PRAXIS_POC_CACHE_DIR`; default `<work-dir>/cache`) |
| `--with-image` / `--skip-image` | Build / do not build the image (default: skip) |
| `--image IMAGE` | Image tag (`PRAXIS_IMAGE`; default `praxis-ai:demo`) |
| `CARGO`, `GO` | Tool binaries (default `cargo`, `go`) |
| `CARGO_TARGET_DIR` | Reuse an existing Cargo target dir for both Rust builds |
| `PRAXIS_CARGO_TARGET_DIR` | Optional separate target dir for the core identity test |
| `CONTAINER_ENGINE` | `podman` or `docker` for `--with-image` (auto-detected) |
| `PRAXIS_IMAGE_BUILD_ARGS` | Extra image-build arguments, word-split by the script |

Use `--work-dir` / `--cache-dir` to relocate build state. Run
`./build-all.sh --help` for the complete interface.

### Low-memory image builds

On a memory-constrained builder, the Containerfile's release LTO link can be
OOM-killed. Retry with a lower-memory release profile:

```bash
PRAXIS_IMAGE_BUILD_ARGS='--build-arg CARGO_PROFILE_RELEASE_LTO=false' \
  ./build-all.sh --with-image
```

The script passes `PRAXIS_AI_FEATURES=full,store-sqlite` to the image build.
The separate `run-demo.sh --build --runtime container` path passes
`PRAXIS_AI_FEATURES=full,openai-all,store-sqlite`.

## Prebuilt binaries

Point the demo at compatible artifacts explicitly:

```bash
./run-demo.sh --runtime host \
  --cli /path/to/praxis \
  --binary /path/to/praxis-ai

# Or via the environment:
PRAXIS_BIN=/path/to/praxis PRAXIS_AI_BIN=/path/to/praxis-ai \
  ./smoke-test.sh --mode host
```

For containers, set `PRAXIS_IMAGE` (and optionally `CONTAINER_ENGINE`):

```bash
PRAXIS_IMAGE=praxis-ai:demo CONTAINER_ENGINE=podman \
  ./smoke-test.sh --mode container
```

`--ai-worktree DIR` still enables `target/debug` lookup, and `--build` runs
the AI build before starting the demo. `build-all.sh` is the preferred path
when all three source branches are needed. For host mode, `run-demo.sh
--build` builds `praxis-ai-cli` and `praxis-ai-proxy` with the
`store-sqlite` feature; for container mode it builds the image from the
worktree's `Containerfile`.

## Equivalent manual build commands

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

See [REFERENCE.md](REFERENCE.md) for runtime flags and state layout, and
[TROUBLESHOOTING.md](TROUBLESHOOTING.md) for build/runtime failures.