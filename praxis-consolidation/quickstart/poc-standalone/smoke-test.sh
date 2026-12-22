#!/usr/bin/env bash
# Non-interactive smoke wrapper for the standalone PoC demo.
#
# Default: run the host demo with a watchdog timeout. `--mode container`
# requires a usable runtime and image and fails rather than skipping.
# `--mock-only` validates the Python harness without needing the Rust CLI.
#
# Bash 3.2 compatible.

set -euo pipefail
umask 077

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)

# Load artifacts produced by build-all.sh when available. Explicit caller
# environment values take precedence over the generated defaults. Set
# PRAXIS_POC_ENV to use a different env file, or PRAXIS_POC_BUILD_DIR to
# point at a different build root.
POC_ENV_FILE=${PRAXIS_POC_ENV:-${PRAXIS_POC_BUILD_DIR:-$SCRIPT_DIR/.build}/env.sh}
POC_ENV_LOADED=
load_poc_env() {
    [ -f "$POC_ENV_FILE" ] || return 0
    saved_praxis_bin=${PRAXIS_BIN-}
    saved_praxis_ai_bin=${PRAXIS_AI_BIN-}
    saved_shadow_adapter_bin=${SHADOW_ADAPTER_BIN-}
    saved_praxis_image=${PRAXIS_IMAGE-}
    # shellcheck disable=SC1090
    . "$POC_ENV_FILE"
    if [ -n "$saved_praxis_bin" ]; then
        PRAXIS_BIN=$saved_praxis_bin
        export PRAXIS_BIN
    fi
    if [ -n "$saved_praxis_ai_bin" ]; then
        PRAXIS_AI_BIN=$saved_praxis_ai_bin
        export PRAXIS_AI_BIN
    fi
    if [ -n "$saved_shadow_adapter_bin" ]; then
        SHADOW_ADAPTER_BIN=$saved_shadow_adapter_bin
        export SHADOW_ADAPTER_BIN
    fi
    if [ -n "$saved_praxis_image" ]; then
        PRAXIS_IMAGE=$saved_praxis_image
        export PRAXIS_IMAGE
    fi
    POC_ENV_LOADED=$POC_ENV_FILE
}
load_poc_env

MODE=host
MOCK_ONLY=0
TIMEOUT=${DEMO_SMOKE_TIMEOUT:-240}
KEEP=${DEMO_KEEP:-0}
EXTRA_ARGS=()

usage() {
    cat <<'EOF'
Usage: ./smoke-test.sh [--mode host|container|all] [--mock-only]
                      [--timeout SECONDS] [--keep] [demo options]

Run the standalone PoC smoke checks. The default mode is host.

Options:
  --mode host|container|all  Which runtime topology to exercise
  --mock-only                Only validate mock_upstream.py and its process
                             behavior; no Rust CLI/server is required
  --timeout SECONDS          Watchdog per phase (default 240;
                             env DEMO_SMOKE_TIMEOUT)
  --keep                     Preserve smoke logs and demo workspaces
                             (env DEMO_KEEP=1)
  -h, --help                 Show this help

Any demo option may also be supplied and is forwarded to run-demo.sh:
  --runtime, --ai-worktree, --cli, --binary, --image, --build,
  --state-dir. Environment variables PRAXIS_BIN, PRAXIS_AI_BIN,
  PRAXIS_IMAGE, CONTAINER_ENGINE, and DEMO_TIMEOUT are also honored.

Container mode fails if no container runtime or usable image is available.
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --mode)
            [ $# -ge 2 ] || { echo "missing value for $1" >&2; exit 2; }
            MODE=$2
            shift 2
            ;;
        --mock-only)
            MOCK_ONLY=1
            shift
            ;;
        --timeout)
            [ $# -ge 2 ] || { echo "missing value for $1" >&2; exit 2; }
            TIMEOUT=$2
            shift 2
            ;;
        --keep)
            KEEP=1
            shift
            ;;
        --runtime|--ai-worktree|--cli|--binary|--image|--state-dir)
            [ $# -ge 2 ] || { echo "missing value for $1" >&2; exit 2; }
            EXTRA_ARGS+=("$1" "$2")
            shift 2
            ;;
        --build)
            EXTRA_ARGS+=("$1")
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "unknown argument: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

case "$MODE" in
    host|container|all) ;;
    *) echo "invalid --mode: $MODE" >&2; exit 2 ;;
esac
case "$TIMEOUT" in
    ''|*[!0-9]*) echo "--timeout must be a positive integer" >&2; exit 2 ;;
esac
[ "$TIMEOUT" -gt 0 ] || { echo "--timeout must be positive" >&2; exit 2; }

if [ -n "$POC_ENV_LOADED" ]; then
    printf '[smoke] loaded build environment: %s\n' "$POC_ENV_LOADED"
fi

command -v python3 >/dev/null 2>&1 || {
    echo "python3 is required" >&2
    exit 1
}

SMOKE_TMP=$(mktemp -d "${TMPDIR:-/tmp}/praxis-poc-smoke.XXXXXX") || exit 1
PHASE_NAMES=()
PHASE_RESULTS=()

cleanup() {
    rc=$?
    set +e
    if [ "$KEEP" -eq 1 ]; then
        printf '[smoke] preserved smoke workspace: %s\n' "$SMOKE_TMP" >&2
    else
        case "$SMOKE_TMP" in
            "${TMPDIR:-/tmp}"/praxis-poc-smoke.*) rm -rf "$SMOKE_TMP" ;;
            *) printf '[smoke] refusing to remove %s\n' "$SMOKE_TMP" >&2 ;;
        esac
    fi
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

record_phase() {
    PHASE_NAMES+=("$1")
    PHASE_RESULTS+=("$2")
}

run_with_timeout() {
    limit=$1
    logfile=$2
    shift 2
    # Run in a subshell with -e so a failing command inside a shell-function
    # phase cannot be masked by later commands. The watchdog itself runs
    # with +e and inspects the child status.
    ( set -e; "$@" ) >"$logfile" 2>&1 &
    pid=$!
    elapsed=0
    while kill -0 "$pid" 2>/dev/null; do
        if [ "$elapsed" -ge "$limit" ]; then
            printf 'phase timed out after %s seconds\n' "$limit" >>"$logfile"
            kill -TERM "$pid" 2>/dev/null
            count=0
            while kill -0 "$pid" 2>/dev/null && [ "$count" -lt 150 ]; do
                sleep 0.1
                count=$((count + 1))
            done
            if kill -0 "$pid" 2>/dev/null; then
                kill -KILL "$pid" 2>/dev/null
            fi
            wait "$pid" 2>/dev/null
            return 124
        fi
        sleep 1
        elapsed=$((elapsed + 1))
    done
    wait "$pid"
    return $?
}

run_phase() {
    name=$1
    shift
    logfile=$SMOKE_TMP/$name.log
    printf '[smoke] running %s...\n' "$name"
    set +e
    run_with_timeout "$TIMEOUT" "$logfile" "$@"
    rc=$?
    set -e
    if [ "$rc" -eq 0 ]; then
        record_phase "$name" PASS
        printf '[smoke] %s: PASS\n' "$name"
    else
        record_phase "$name" FAIL
        printf '[smoke] %s: FAIL (exit %s)\n' "$name" "$rc" >&2
        printf '[smoke] full phase log: %s (use --keep to preserve it)\n' \
            "$logfile" >&2
    fi
    return 0
}

fail_phase() {
    name=$1
    message=$2
    logfile=$SMOKE_TMP/$name.log
    printf '%s\n' "$message" >"$logfile"
    record_phase "$name" FAIL
    printf '[smoke] %s: FAIL: %s\n' "$name" "$message" >&2
}

# ---------------------------------------------------------------------------
# Mock-only phases
# ---------------------------------------------------------------------------
mock_syntax_phase() {
    if python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 8) else 1)'; then
        PYTHONPYCACHEPREFIX="$SMOKE_TMP/pycache" \
            python3 -m py_compile "$SCRIPT_DIR/mock_upstream.py"
    else
        if ! python3 -m py_compile "$SCRIPT_DIR/mock_upstream.py"; then
            rm -rf "$SCRIPT_DIR/__pycache__"
            return 1
        fi
        rm -rf "$SCRIPT_DIR/__pycache__"
    fi
    python3 - "$SCRIPT_DIR/mock_upstream.py" <<'PY'
import ast
import sys

with open(sys.argv[1], "rb") as handle:
    ast.parse(handle.read(), filename=sys.argv[1])
PY
}

mock_process_phase() {
    work=$SMOKE_TMP/mock-process
    mkdir -p "$work"
    python3 - "$work/token" <<'PY'
import os
import secrets
import sys

path = sys.argv[1]
fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
with os.fdopen(fd, "w", encoding="utf-8") as handle:
    handle.write(secrets.token_urlsafe(32) + "\n")
PY
    python3 "$SCRIPT_DIR/mock_upstream.py" \
        --bind 127.0.0.1 \
        --port 0 \
        --port-file "$work/port" \
        --capture "$work/capture.jsonl" \
        --expected-token-file "$work/token" \
        >"$work/stdout" 2>"$work/stderr" &
    mock_pid=$!
    deadline=$(($(date +%s) + 15))
    while [ ! -s "$work/port" ]; do
        if ! kill -0 "$mock_pid" 2>/dev/null; then
            wait "$mock_pid" 2>/dev/null
            echo "mock exited before writing its port" >&2
            return 1
        fi
        if [ "$(date +%s)" -ge "$deadline" ]; then
            echo "timed out waiting for mock port" >&2
            kill -TERM "$mock_pid" 2>/dev/null
            return 1
        fi
        sleep 0.05
    done
    if ! python3 - "$work" <<'PY'
import json
import os
import stat
import sys
import urllib.error
import urllib.request

work = sys.argv[1]
port = int(open(os.path.join(work, "port")).read().strip())
token = open(os.path.join(work, "token"), "rb").read().strip()


def request(method, path, auth_token=None, payload=None):
    headers = {"Accept": "application/json"}
    data = None
    if auth_token is not None:
        headers["Authorization"] = "Bearer " + auth_token.decode("ascii")
    if payload is not None:
        data = json.dumps(payload).encode("utf-8")
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(
        "http://127.0.0.1:%d%s" % (port, path),
        data=data,
        headers=headers,
        method=method,
    )
    try:
        with urllib.request.urlopen(req, timeout=5) as response:
            return response.status, json.loads(response.read().decode("utf-8"))
    except urllib.error.HTTPError as error:
        return error.code, json.loads(error.read().decode("utf-8"))


status, health = request("GET", "/health")
assert status == 200 and health["status"] == "ok", "health"
status, chat = request(
    "POST",
    "/v1/chat/completions",
    token,
    {"model": "provider/model-a", "messages": [], "stream": False},
)
assert status == 200, "chat status"
assert chat["choices"][0]["message"]["content"] == "hello from mock upstream"
assert chat["model"] == "provider/model-a"
status, _ = request(
    "POST",
    "/v1/chat/completions",
    b"wrong-token",
    {"model": "provider/model-a"},
)
assert status == 401, "wrong token"
status, _ = request("GET", "/unknown")
assert status == 404, "unknown path"
status, stream = request(
    "POST",
    "/v1/chat/completions",
    token,
    {"model": "provider/model-a", "stream": True},
)
assert status == 400 and stream["error"]["code"] == "mock_streaming_unsupported"
for name in ("token", "port", "capture.jsonl"):
    mode = stat.S_IMODE(os.stat(os.path.join(work, name)).st_mode)
    assert mode == 0o600, "%s mode %o" % (name, mode)
with open(os.path.join(work, "capture.jsonl"), "rb") as handle:
    capture = handle.read()
assert token not in capture, "token in capture"
assert b"Bearer " not in capture, "authorization in capture"
entries = [json.loads(line) for line in capture.splitlines()]
success = [
    entry for entry in entries
    if entry["path"] == "/v1/chat/completions"
    and entry["response_status"] == 200
]
assert len(success) == 1, "successful capture count"
entry = success[0]
assert entry["upstream_credential_ok"] is True
assert entry["consumer_authorization_present"] is False
assert entry["consumer_x_api_key_present"] is False
assert entry["model"] == "provider/model-a"
PY
    then
        kill -TERM "$mock_pid" 2>/dev/null
        wait "$mock_pid" 2>/dev/null
        return 1
    fi
    kill -TERM "$mock_pid"
    wait "$mock_pid"
    rc=$?
    if [ "$rc" -ne 0 ]; then
        echo "mock did not exit cleanly on SIGTERM (exit $rc)" >&2
        return 1
    fi
    return 0
}

run_phase mock-syntax mock_syntax_phase
run_phase mock-self-test python3 "$SCRIPT_DIR/mock_upstream.py" --self-test
run_phase mock-process mock_process_phase

if [ "$MOCK_ONLY" -eq 1 ]; then
    printf '\n[smoke] mock-only summary\n'
    status=0
    index=0
    while [ "$index" -lt "${#PHASE_NAMES[@]}" ]; do
        printf '  %-20s %s\n' "${PHASE_NAMES[$index]}" "${PHASE_RESULTS[$index]}"
        [ "${PHASE_RESULTS[$index]}" = PASS ] || status=1
        index=$((index + 1))
    done
    exit "$status"
fi

# ---------------------------------------------------------------------------
# Demo phases
# ---------------------------------------------------------------------------
run_host_phase() {
    args=(--runtime host --ci)
    if [ "$KEEP" -eq 1 ]; then
        args+=(--keep)
    fi
    if [ "${#EXTRA_ARGS[@]}" -gt 0 ]; then
        args+=("${EXTRA_ARGS[@]}")
    fi
    run_phase host "$SCRIPT_DIR/run-demo.sh" "${args[@]}"
}

container_engine() {
    if [ -n "${CONTAINER_ENGINE:-}" ]; then
        printf '%s\n' "$CONTAINER_ENGINE"
    elif command -v podman >/dev/null 2>&1; then
        printf 'podman\n'
    elif command -v docker >/dev/null 2>&1; then
        printf 'docker\n'
    else
        return 1
    fi
}

run_container_phase() {
    engine=$(container_engine) || {
        fail_phase container "no podman/docker runtime found; container mode is not skipped"
        return 0
    }
    case "$engine" in
        podman|docker) ;;
        *) fail_phase container "invalid CONTAINER_ENGINE: $engine"; return 0 ;;
    esac
    build_requested=0
    if [ "${#EXTRA_ARGS[@]}" -gt 0 ]; then
        for arg in "${EXTRA_ARGS[@]}"; do
            [ "$arg" = "--build" ] && build_requested=1
        done
    fi
    if [ "$build_requested" -eq 0 ]; then
        image=${PRAXIS_IMAGE:-praxis-ai:demo}
        if ! "$engine" image inspect "$image" >/dev/null 2>&1; then
            fail_phase container \
                "image $image not found; build it or set PRAXIS_IMAGE (see README.md)"
            return 0
        fi
    fi
    args=(--runtime container --ci)
    if [ "$KEEP" -eq 1 ]; then
        args+=(--keep)
    fi
    if [ "${#EXTRA_ARGS[@]}" -gt 0 ]; then
        args+=("${EXTRA_ARGS[@]}")
    fi
    run_phase container "$SCRIPT_DIR/run-demo.sh" "${args[@]}"
}

case "$MODE" in
    host)
        run_host_phase
        ;;
    container)
        run_container_phase
        ;;
    all)
        run_host_phase
        run_container_phase
        ;;
esac

printf '\n[smoke] summary\n'
status=0
index=0
while [ "$index" -lt "${#PHASE_NAMES[@]}" ]; do
    printf '  %-20s %s\n' "${PHASE_NAMES[$index]}" "${PHASE_RESULTS[$index]}"
    [ "${PHASE_RESULTS[$index]}" = PASS ] || status=1
    index=$((index + 1))
done
exit "$status"
