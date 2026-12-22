# Troubleshooting the standalone PoC

Operational failure behavior, log locations, cleanup, and recovery for the
[standalone PoC demo](README.md). Build-specific options are in
[BUILD.md](BUILD.md); runtime details are in [REFERENCE.md](REFERENCE.md).

## Where to look first

| What | Default location / command |
|---|---|
| Demo workspace | Fresh `mktemp -d` (`/tmp/praxis-poc-demo.*`); path is printed with `--keep` |
| CLI stdout/stderr and HTTP bodies | `$WORK/out/` |
| Generated state and config | `$WORK/state/`, `$WORK/config/` |
| Host server / init logs | `$WORK/state/logs/praxis-ai.log`, `$WORK/state/logs/init.log` |
| Identity-bearing host PID record | `$WORK/state/run/praxis-ai.pid` |
| Mock output and capture | `$WORK/out/mock.stdout`, `$WORK/out/mock.stderr`, `$WORK/mock-capture.jsonl` |
| Container evidence (captured before cleanup) | `$WORK/out/container.log`, `$WORK/out/container-inspect.json` |
| Smoke-test phase logs | `/tmp/praxis-poc-smoke.*`; use `smoke-test.sh --keep` to preserve them |

An explicit `--state-dir DIR` is used instead of `$WORK/state` and is never
removed by the harness. On failure, `run-demo.sh` prints the capture/state
locations and suggests `--keep`.

## Failure behavior

The harness is deliberately strict:

- **Missing/old CLI or server fails fast.** There is no fallback to a mock
  `praxis` implementation. `praxis CLI not found` and
  `praxis-ai binary not found` are hard errors.
- **Container mode is not skipped.** Missing Docker/Podman or a missing image
  is a failure, not a pass. `--mode all` runs host and container sequentially
  and reports both results.
- **Readiness is semantic.** `ready` requires authenticated
  `GET /admin/v1/status` with `ready:true`. `health` checks listener
  reachability only; a consumer `401` proves reachability, not readiness.
- **Dynamic ports fail rather than drift.** The CLI records selected ports and
  fails on collision instead of silently changing them. Re-run with a fresh
  temporary state.
- **Host process identity fails closed.** Cleanup signals a host server only
  after re-verifying the identity-bearing PID record (state/config paths,
  tenant/instance, runtime id, process-start identity). An incompatible future
  PID-record format fails closed rather than risking a wrong kill. There is no
  `praxis stop` command in this cut.
- **A secret-leak assertion is a real failure.** Treat it that way: re-run
  with `--keep`, inspect only the named file locally, and do not paste
  captures into public issues.
- **Unsupported commands must be rejected.** If an explicitly unsupported
  aspirational command is accepted, the CLI is too permissive or too old and
  the smoke test must fail.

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

## Common failures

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
| Container image missing `store-sqlite`/status | Rebuild from the updated tree. `build-all.sh --with-image` passes `--build-arg PRAXIS_AI_FEATURES=full,store-sqlite`; `run-demo.sh --build --runtime container` passes `--build-arg PRAXIS_AI_FEATURES=full,openai-all,store-sqlite`. |
| Container mode fails with no runtime/image | Intentional. Install Docker/Podman, build/tag the image, or set `PRAXIS_IMAGE`; container mode is not skipped. |
| Image build is OOM-killed | Retry with `PRAXIS_IMAGE_BUILD_ARGS='--build-arg CARGO_PROFILE_RELEASE_LTO=false' ./build-all.sh --with-image` (see [BUILD.md](BUILD.md#low-memory-image-builds)). |
| Secret-leak assertion fails | Treat it as a real failure. Re-run with `--keep`, inspect only the named file locally, and do not paste captures into public issues. |
| Unsupported command was accepted | The CLI is too permissive or too old. The smoke test must fail. |
| `mock-only` passes but host fails | The Python harness is healthy; the Rust CLI/server is missing or does not yet implement the planned contract. |

For artifact/source problems, see [BUILD.md](BUILD.md). For the exact runtime
contract being exercised, see [REFERENCE.md](REFERENCE.md).