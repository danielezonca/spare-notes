#!/usr/bin/env bash
# Standalone PoC demo harness for the praxis CLI/server contract.
#
# This is a test harness for a loopback-only, single-tenant demo with a
# stdlib-Python mock upstream. It is not a production installer and it does
# not claim the aspirational quickstart surface exists.
#
# Bash 3.2 compatible (macOS system bash). No associative arrays, mapfile,
# ${var,,}, |&, or wait -n.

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

MODE=${DEMO_MODE:-host}
KEEP=${DEMO_KEEP:-0}
CI_MODE=0
AI_WORKTREE=${PRAXIS_AI_WORKTREE:-}
CLI=${PRAXIS_BIN:-}
AI_BIN=${PRAXIS_AI_BIN:-}
IMAGE=${PRAXIS_IMAGE:-praxis-ai:demo}
ENGINE_OVERRIDE=${CONTAINER_ENGINE:-}
STATE_DIR_OVERRIDE=
BUILD=0
CLI_EXPLICIT=0
AI_EXPLICIT=0
DEMO_TIMEOUT=${DEMO_TIMEOUT:-60}
DEMO_HTTP_TIMEOUT=${DEMO_HTTP_TIMEOUT:-15}

CLI_SEQ=0
MOCK_PID=
MOCK_PORT=
ADMIN_URL=
CONSUMER_URL=
RUN_JSON=
HOST_PID_FILE=
HOST_PID=
CONTAINER_NAME=
VOLUME_NAME=
ENGINE=
CLEANED=0

log() {
    printf '[demo] %s\n' "$*"
}

fail() {
    printf '[demo] FAIL: %s\n' "$*" >&2
    if [ -n "${OUT:-}" ]; then
        printf '[demo] CLI captures: %s\n' "$OUT" >&2
    fi
    if [ -n "${STATE_DIR:-}" ]; then
        printf '[demo] state and server logs: %s\n' "$STATE_DIR" >&2
    fi
    printf '[demo] re-run with --keep to preserve the workspace\n' >&2
    exit 1
}

usage() {
    cat <<'EOF'
Usage: ./run-demo.sh [options]

Run the standalone PoC demo against the real `praxis` CLI and `praxis-ai`
server. A stdlib-Python mock upstream stands in for a model provider.

Options:
  --runtime host|container  Topology to exercise (default: host; env DEMO_MODE)
  --mode host|container     Alias for --runtime
  --ai-worktree DIR         Writable praxis-proxy/ai worktree for --build or
                            target/debug binary lookup (env PRAXIS_AI_WORKTREE)
  --cli PATH                praxis CLI binary (env PRAXIS_BIN)
  --binary PATH             praxis-ai server binary for host mode
                            (env PRAXIS_AI_BIN)
  --image IMAGE             Container image (env PRAXIS_IMAGE;
                            default praxis-ai:demo)
  --build                   Build required artifacts from --ai-worktree first
  --state-dir DIR           Use DIR for gateway state instead of a temp dir
                            (the caller owns cleanup of an explicit DIR)
  --keep                    Preserve the temporary workspace on exit
                            (env DEMO_KEEP=1). Processes/containers/volumes
                            are still stopped/removed.
  --ci                      Non-interactive CI output (no prompts/color)
  -h, --help                Show this help

Environment:
  PRAXIS_BIN, PRAXIS_AI_BIN, PRAXIS_IMAGE, CONTAINER_ENGINE,
  PRAXIS_AI_WORKTREE, PRAXIS_CONFIG_DIR/PRAXIS_STATE_DIR (overridden to the
  temporary workspace), DEMO_TIMEOUT (readiness seconds, default 60),
  DEMO_HTTP_TIMEOUT (per-request seconds, default 15), DEMO_KEEP,
  DEMO_UPSTREAM_HOST (override the host-gateway alias in container mode).

The script never uses fixed gateway ports: `praxis init` selects free
loopback ports and the mock writes its own dynamic port to a 0600 file.
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --runtime|--mode)
            [ $# -ge 2 ] || { echo "missing value for $1" >&2; exit 2; }
            MODE=$2
            shift 2
            ;;
        --ai-worktree)
            [ $# -ge 2 ] || { echo "missing value for $1" >&2; exit 2; }
            AI_WORKTREE=$2
            shift 2
            ;;
        --cli)
            [ $# -ge 2 ] || { echo "missing value for $1" >&2; exit 2; }
            CLI=$2
            CLI_EXPLICIT=1
            shift 2
            ;;
        --binary)
            [ $# -ge 2 ] || { echo "missing value for $1" >&2; exit 2; }
            AI_BIN=$2
            AI_EXPLICIT=1
            shift 2
            ;;
        --image)
            [ $# -ge 2 ] || { echo "missing value for $1" >&2; exit 2; }
            IMAGE=$2
            shift 2
            ;;
        --build)
            BUILD=1
            shift
            ;;
        --state-dir)
            [ $# -ge 2 ] || { echo "missing value for $1" >&2; exit 2; }
            STATE_DIR_OVERRIDE=$2
            shift 2
            ;;
        --keep)
            KEEP=1
            shift
            ;;
        --ci)
            CI_MODE=1
            export CI=1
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
    host|container) ;;
    *)
        echo "invalid --runtime: $MODE (expected host or container)" >&2
        exit 2
        ;;
esac
case "$KEEP" in
    0|1) ;;
    *) echo "DEMO_KEEP must be 0 or 1" >&2; exit 2 ;;
esac

if [ -n "$POC_ENV_LOADED" ]; then
    log "loaded build environment: $POC_ENV_LOADED"
fi

command -v python3 >/dev/null 2>&1 || {
    echo "python3 is required" >&2
    exit 1
}

WORK=$(mktemp -d "${TMPDIR:-/tmp}/praxis-poc-demo.XXXXXX") || exit 1
OUT=$WORK/out
PYDIR=$WORK/py
mkdir -p "$OUT" "$PYDIR" "$WORK/credentials" "$WORK/tmp"

if [ -n "$STATE_DIR_OVERRIDE" ]; then
    STATE_DIR=$STATE_DIR_OVERRIDE
    STATE_IS_EXPLICIT=1
else
    STATE_DIR=$WORK/state
    STATE_IS_EXPLICIT=0
fi

# The CLI must never touch the caller's real config/state roots.
export PRAXIS_CONFIG_DIR="$WORK/config"
export PRAXIS_STATE_DIR="$WORK/state-root"
mkdir -p "$PRAXIS_CONFIG_DIR" "$PRAXIS_STATE_DIR"

CHECKS=$PYDIR/checks.py
HTTP_REQUEST=$PYDIR/http_request.py
VERIFIED_STOP=$PYDIR/verified_stop.py
MOCK_CAPTURE=$WORK/mock-capture.jsonl
UPSTREAM_TOKEN_INPUT=$WORK/upstream-token.input
ADMIN_KEY_FILE=$STATE_DIR/credentials/admin.key
CONSUMER_KEY_FILE=$WORK/credentials/demokey.key

# ---------------------------------------------------------------------------
# Runtime Python helpers (kept out of the repository; the demo directory has
# exactly the four documented files).
# ---------------------------------------------------------------------------
write_helpers() {
    cat >"$CHECKS" <<'PY'
import ipaddress
import json
import os
import stat
import sys
import urllib.parse


def fail(message):
    sys.stderr.write("check failed: %s\n" % message)
    sys.exit(1)


def expect(condition, message):
    if not condition:
        fail(message)


def load(path):
    try:
        with open(path, "rb") as handle:
            return json.load(handle)
    except Exception as error:
        fail("cannot parse JSON %s (%s)" % (path, type(error).__name__))


def is_int(value):
    return isinstance(value, int) and not isinstance(value, bool)


def loopback_url(value):
    if not isinstance(value, str):
        return False
    try:
        parsed = urllib.parse.urlsplit(value)
        if parsed.scheme not in ("http", "https") or parsed.hostname is None:
            return False
        if parsed.username or parsed.password:
            return False
        return ipaddress.ip_address(parsed.hostname).is_loopback
    except ValueError:
        return False


def forbidden(value, names, path="$"):
    found = []
    if isinstance(value, dict):
        for key, child in value.items():
            if key in names:
                found.append(path + "." + key)
            found.extend(forbidden(child, names, path + "." + key))
    elif isinstance(value, list):
        for index, child in enumerate(value):
            found.extend(forbidden(child, names, "%s[%d]" % (path, index)))
    return found


def local_admin_id(path):
    try:
        with open(path, "r", encoding="utf-8") as handle:
            value = handle.read()
    except OSError:
        fail("cannot read local admin key %s" % path)
    value = value.rstrip("\r\n")
    if not value.startswith("padmin-"):
        fail("local admin key has wrong prefix")
    key_id, separator, secret = value[len("padmin-"):].partition("_")
    expect(separator == "_", "local admin key has no separator")
    expect(len(key_id) == 20, "local admin key id length")
    expect(len(secret) == 43, "local admin secret length")
    return key_id


def command_ready(argv):
    data = load(argv[0])
    phase = argv[1] if len(argv) > 1 else "post"
    expect(data.get("ready") is True, "ready is not true")
    expect(data.get("hydration") == "ready", "hydration is not ready")
    expect(is_int(data.get("revision")), "revision is not an integer")
    identity = data.get("identity")
    expect(isinstance(identity, dict), "identity is missing")
    expect(identity.get("tenant_id") == "tenant-a", "tenant identity mismatch")
    expect(identity.get("instance_id") == "gateway-a", "instance identity mismatch")
    bootstrap = data.get("bootstrap")
    expect(isinstance(bootstrap, dict), "bootstrap status is missing")
    if phase == "pre":
        expect(bootstrap.get("bootstrapped") is False,
               "pre-bootstrap bootstrapped is not false")
        expect(bootstrap.get("bootstrap_available") is True,
               "pre-bootstrap bootstrap_available is not true")
    elif phase == "post":
        expect(bootstrap.get("bootstrapped") is True,
               "post-bootstrap bootstrapped is not true")
        expect(bootstrap.get("bootstrap_available") is False,
               "post-bootstrap bootstrap_available is not false")


def command_health(argv):
    data = load(argv[0])
    admin = data.get("admin")
    consumer = data.get("consumer")
    expect(isinstance(admin, dict), "health admin result missing")
    expect(isinstance(consumer, dict), "health consumer result missing")
    expect(admin.get("reachable") is True, "admin listener is not reachable")
    expect(consumer.get("reachable") is True, "consumer listener is not reachable")
    expect(admin.get("http_status") == 200, "admin health HTTP status is not 200")
    expect(consumer.get("http_status") == 401,
           "consumer health HTTP status is not the expected 401")


def command_run(argv):
    data = load(argv[0])
    expected_mode = argv[1]
    expect(data.get("mode") == expected_mode, "run mode mismatch")
    expect(data.get("ready") is True, "run did not report ready")
    expect(is_int(data.get("revision")), "run revision is not an integer")
    expect(isinstance(data.get("already_running"), bool),
           "run already_running is not boolean")
    expect(loopback_url(data.get("admin_url")), "admin URL is not loopback HTTP")
    expect(loopback_url(data.get("consumer_url")), "consumer URL is not loopback HTTP")
    admin_port = urllib.parse.urlsplit(data["admin_url"]).port
    consumer_port = urllib.parse.urlsplit(data["consumer_url"]).port
    expect(admin_port != consumer_port, "admin and consumer share a port")
    if expected_mode == "host":
        host = data.get("host")
        expect(isinstance(host, dict), "host run metadata missing")
        expect(is_int(host.get("pid")) and host["pid"] > 1, "host pid missing")
        expect(isinstance(host.get("pid_file"), str), "host pid_file missing")
        expect(isinstance(host.get("log_file"), str), "host log_file missing")
        expect(data.get("container") is None, "host run has container metadata")
    else:
        container = data.get("container")
        expect(isinstance(container, dict), "container run metadata missing")
        expect(isinstance(container.get("name"), str) and container["name"],
               "container name missing")
        expect(isinstance(container.get("volume"), str) and container["volume"],
               "container volume missing")
        runtime = container.get("runtime")
        expect(os.path.basename(str(runtime)) in ("podman", "docker"),
               "container runtime is not podman/docker")
        expect(isinstance(container.get("image"), str), "container image missing")
        expect(data.get("host") is None, "container run has host metadata")


def command_models(argv):
    data = load(argv[0])
    items = data.get("items")
    expect(isinstance(items, list), "models items missing")
    found = False
    for model in items:
        if isinstance(model, dict) and model.get("id") == "ns/demo-model":
            found = True
            expect(model.get("model_id") == "model-a", "seeded model id mismatch")
            expect(model.get("target_model") == "provider/model-a",
                   "seeded target model mismatch")
            expect("model-a-alias" in model.get("aliases", []),
                   "seeded model alias missing")
    expect(found, "seeded model ns/demo-model not found")


def command_subscriptions(argv):
    data = load(argv[0])
    items = data.get("items")
    expect(isinstance(items, list), "subscriptions items missing")
    found = False
    for subscription in items:
        if isinstance(subscription, dict) and \
                subscription.get("id") == "ns/demo-subscription":
            found = True
            expect("ns/demo-model" in subscription.get("model_refs", []),
                   "subscription model reference missing")
    expect(found, "seeded subscription ns/demo-subscription not found")


def command_keycreate(argv):
    data = load(argv[0])
    key_path = argv[1]
    expect(is_int(data.get("revision")), "key create revision missing")
    api_key = data.get("api_key")
    expect(isinstance(api_key, dict), "key create metadata missing")
    expect(api_key.get("id") == "demokey", "created key id mismatch")
    expect(api_key.get("username") == "alice", "created key username mismatch")
    credential_file = data.get("credential_file")
    expect(isinstance(credential_file, str) and
           os.path.realpath(credential_file) == os.path.realpath(key_path),
           "key create credential_file mismatch")
    bad = forbidden(data, {"plaintext", "key", "key_hash"})
    expect(not bad, "key create output contains key material: " + ", ".join(bad))


def command_keylist(argv):
    data = load(argv[0])
    items = data.get("items")
    expect(isinstance(items, list), "keys items missing")
    expect(any(isinstance(item, dict) and item.get("id") == "demokey"
               for item in items), "demokey not in keys list")
    bad = forbidden(data, {"plaintext", "key", "key_hash", "source"})
    expect(not bad, "keys list contains key material: " + ", ".join(bad))


def command_admin_key_list(argv):
    data = load(argv[0])
    key_id = local_admin_id(argv[1])
    items = data.get("items")
    expect(isinstance(items, list), "admin keys items missing")
    expect(any(isinstance(item, dict) and item.get("id") == key_id
               for item in items), "bootstrap admin key not in admin keys list")
    bad = forbidden(data, {"plaintext", "key", "key_hash"})
    expect(not bad, "admin keys list contains key material: " + ", ".join(bad))


def command_bootstrap_out(argv):
    data = load(argv[0])
    key_id = local_admin_id(argv[1])
    admin_key = data.get("admin_key")
    expect(isinstance(admin_key, dict), "bootstrap admin_key metadata missing")
    expect(admin_key.get("id") == key_id, "bootstrap key id does not match file")
    credential_file = data.get("credential_file")
    expect(isinstance(credential_file, str) and
           os.path.realpath(credential_file) == os.path.realpath(argv[1]),
           "bootstrap credential_file mismatch")
    bad = forbidden(data, {"plaintext", "key", "key_hash"})
    expect(not bad, "bootstrap output contains key material: " + ", ".join(bad))


def command_validate(argv):
    data = load(argv[0])
    expected = argv[1]
    if expected == "true":
        expect(data.get("valid") is True, "key validation is not valid")
    else:
        expect(data.get("valid") is False, "key validation is not invalid")
        if len(argv) > 2:
            expect(data.get("reason") == argv[2],
                   "key validation reason is not %s" % argv[2])
    bad = forbidden(data, {"plaintext", "key", "key_hash"})
    expect(not bad, "validate output contains key material: " + ", ".join(bad))


def command_consumer_models(argv):
    data = load(argv[0])
    models = data.get("data")
    expect(isinstance(models, list) and models, "consumer model list is empty")
    expect(models[0].get("id") == "model-a", "first consumer model is not model-a")
    for model in models:
        expect(isinstance(model, dict), "consumer model is not an object")
        for field in ("id", "object", "created", "owned_by", "ready"):
            expect(field in model, "consumer model lacks %s" % field)
        expect(model.get("object") == "model", "consumer model object field")
        expect(model.get("ready") is True, "consumer model ready is not true")


def command_chat(argv):
    body_path, status_path = argv[0], argv[1]
    status = open(status_path).read().strip()
    expect(status == "200", "chat HTTP status is %s, expected 200" % status)
    data = load(body_path)
    expect(data.get("model") in ("provider/model-a", "model-a-alias"),
           "chat response model missing")
    choices = data.get("choices")
    expect(isinstance(choices, list) and choices, "chat choices missing")
    message = choices[0].get("message") if isinstance(choices[0], dict) else None
    expect(isinstance(message, dict), "chat message missing")
    expect("hello from mock upstream" in message.get("content", ""),
           "chat marker missing")
    expect(data.get("usage") == {
        "prompt_tokens": 7,
        "completion_tokens": 5,
        "total_tokens": 12,
    }, "chat usage mismatch")


def command_stream_reject(argv):
    body_path, status_path = argv[0], argv[1]
    status = open(status_path).read().strip()
    expect(status == "400", "streaming HTTP status is %s, expected 400" % status)
    data = load(body_path)
    error = data.get("error")
    expect(isinstance(error, dict), "streaming error envelope missing")
    expect(error.get("code") == "streaming_not_supported",
           "streaming error code is not streaming_not_supported")


def command_http_status(argv):
    status_path, expected = argv[0], argv[1]
    actual = open(status_path).read().strip()
    expect(actual == expected,
           "HTTP status is %s, expected %s" % (actual, expected))


def command_capture(argv):
    path = argv[0]
    with open(path, "rb") as handle:
        raw = handle.read()
    expect(b"Bearer " not in raw, "raw Authorization value in mock capture")
    entries = []
    for line in raw.splitlines():
        try:
            entries.append(json.loads(line.decode("utf-8")))
        except Exception:
            fail("mock capture contains a non-JSON line")
    found = False
    for entry in entries:
        expect(isinstance(entry, dict), "mock capture entry is not an object")
        for key in entry:
            expect(key.lower() not in
                   ("authorization", "x-api-key", "proxy-authorization"),
                   "mock capture contains a raw credential header")
        if entry.get("path") == "/v1/chat/completions" and \
                entry.get("response_status") == 200:
            found = True
            expect(entry.get("method") == "POST", "capture chat method")
            expect(entry.get("model") == "provider/model-a",
                   "capture did not see rewritten target model")
            expect(entry.get("upstream_credential_ok") is True,
                   "mock did not receive the expected provider credential")
            expect(entry.get("consumer_authorization_present") is False,
                   "consumer Authorization reached the mock upstream")
            expect(entry.get("consumer_x_api_key_present") is False,
                   "consumer x-api-key reached the mock upstream")
            body = entry.get("request_body")
            expect(isinstance(body, dict), "capture request body missing")
            expect(body.get("model") == "provider/model-a",
                   "capture body was not rewritten to target model")
    expect(found, "no successful chat request in mock capture")


def command_audit(argv):
    data = load(argv[0])
    items = data.get("items")
    expect(isinstance(items, list), "audit items missing")
    found = False
    for event in items:
        if isinstance(event, dict) and event.get("action") == "api_key.revoke":
            expect(event.get("result") == "allow", "revoke audit is not allow")
            expect("demokey" in str(event.get("target", "")),
                   "revoke audit target is not demokey")
            found = True
    expect(found, "api_key.revoke allow event not found")


def command_run_already(argv):
    data = load(argv[0])
    expected_mode = argv[1]
    expected_identity = argv[2]
    expect(data.get("already_running") is True, "second run is not already_running")
    expect(data.get("ready") is True, "already-running instance is not ready")
    if expected_mode == "host":
        expect(str(data.get("host", {}).get("pid")) == expected_identity,
               "already-running host pid changed")
    else:
        expect(data.get("container", {}).get("name") == expected_identity,
               "already-running container name changed")


def expected_volume_bind(bind, expected_volume):
    # Docker leaves HostConfig.Binds null for `--mount`; Podman records the
    # named volume there as source:destination:options. Accept only that exact
    # volume and reject every host-path bind.
    if not isinstance(bind, str):
        return False
    parts = bind.split(":")
    if len(parts) not in (2, 3):
        return False
    if parts[0] != expected_volume or parts[1] != "/var/lib/praxis":
        return False
    if len(parts) == 3:
        options = parts[2]
        if not options or "/" in options or "\\" in options:
            return False
    return True


def expected_host_config_mount(mount, expected_volume):
    # Docker exposes `--mount` through HostConfig.Mounts; Podman leaves it
    # null. Accept only the same named volume in either representation.
    if not isinstance(mount, dict):
        return False
    mount_type = mount.get("Type", mount.get("type"))
    source = mount.get("Source", mount.get("source"))
    target = mount.get("Target", mount.get("Destination",
             mount.get("target", mount.get("destination"))))
    return (mount_type == "volume" and source == expected_volume and
            target == "/var/lib/praxis")


def command_container_inspect(argv):
    data = load(argv[0])
    expected_volume = argv[1]
    expect(isinstance(data, list) and data, "container inspect is empty")
    container = data[0]
    mounts = container.get("Mounts")
    expect(isinstance(mounts, list) and len(mounts) == 1,
           "serving container must have exactly one mount")
    mount = mounts[0]
    expect(mount.get("Type") == "volume", "serving mount is not a named volume")
    expect(mount.get("Destination") == "/var/lib/praxis",
           "serving volume destination is not /var/lib/praxis")
    expect(mount.get("Name") == expected_volume, "serving volume name mismatch")
    host_config = container.get("HostConfig", {})
    binds = host_config.get("Binds")
    if binds is None:
        binds = []
    expect(isinstance(binds, list), "serving container Binds is not a list")
    for bind in binds:
        expect(expected_volume_bind(bind, expected_volume),
               "serving container has a host/unexpected bind mount: %s" % (bind,))
    host_mounts = host_config.get("Mounts")
    if host_mounts is None:
        host_mounts = []
    expect(isinstance(host_mounts, list),
           "serving container HostConfig.Mounts is not a list")
    for host_mount in host_mounts:
        expect(expected_host_config_mount(host_mount, expected_volume),
               "serving container has a host/unexpected configured mount")
    expect(not host_config.get("VolumesFrom"),
           "serving container mounts volumes from another container")
    port_bindings = host_config.get("PortBindings") or {}
    expect(set(port_bindings.keys()) == {"9201/tcp", "9202/tcp"},
           "serving container publishes unexpected ports")
    for port in ("9201/tcp", "9202/tcp"):
        bindings = port_bindings[port]
        expect(isinstance(bindings, list) and bindings,
               "missing published binding for %s" % port)
        for binding in bindings:
            expect(binding.get("HostIp") == "127.0.0.1",
                   "%s is not published on loopback only" % port)
    config = container.get("Config", {})
    env = config.get("Env") or []
    command = config.get("Cmd") or []
    for value in list(env) + list(command):
        expect("bootstrap-token" not in str(value),
               "serving container references bootstrap-token")
        expect("resources.yaml" not in str(value),
               "serving container references resources.yaml")


def command_mode(argv):
    path, expected_text = argv[0], argv[1]
    expected = int(expected_text, 8)
    expect(not os.path.islink(path), "%s is a symlink" % path)
    try:
        actual = stat.S_IMODE(os.stat(path).st_mode)
    except OSError:
        fail("missing path %s" % path)
    expect(actual == expected, "%s mode is %o, expected %s" % (path, actual, expected_text))


def command_get(argv):
    data = load(argv[0])
    current = data
    for part in argv[1].split("."):
        if isinstance(current, dict) and part in current:
            current = current[part]
        else:
            fail("missing JSON field %s" % argv[1])
    if isinstance(current, bool):
        print("true" if current else "false")
    elif current is None:
        pass
    elif isinstance(current, (dict, list)):
        print(json.dumps(current, separators=(",", ":")))
    else:
        print(current)


def command_text_equals(argv):
    with open(argv[0], "r", encoding="utf-8") as handle:
        actual = handle.read().strip()
    expect(actual == argv[1], "%s does not contain expected text" % argv[0])


def command_leak(argv):
    secrets = []
    targets = []
    index = 0
    while index < len(argv):
        if argv[index] == "--secret" and index + 1 < len(argv):
            secrets.append(argv[index + 1])
            index += 2
        elif argv[index] == "--target" and index + 1 < len(argv):
            targets.append(argv[index + 1])
            index += 2
        else:
            fail("invalid leak-scan arguments")
    needles = []
    for spec in secrets:
        label, separator, path = spec.partition("=")
        expect(bool(separator), "bad secret spec")
        with open(path, "rb") as handle:
            value = handle.read()
        if value.endswith(b"\n"):
            value = value[:-1]
        if value.endswith(b"\r"):
            value = value[:-1]
        if value:
            needles.append((label, value))
    files = []
    for target in targets:
        if os.path.isdir(target):
            for root, _directories, names in os.walk(target):
                for name in names:
                    files.append(os.path.join(root, name))
        elif os.path.isfile(target):
            files.append(target)

    def contains(path, needle):
        overlap = max(len(needle) - 1, 0)
        previous = b""
        with open(path, "rb") as handle:
            while True:
                chunk = handle.read(1024 * 1024)
                if not chunk:
                    return False
                data = previous + chunk
                if needle in data:
                    return True
                previous = data[-overlap:] if overlap else b""

    leaks = []
    for path in files:
        for label, needle in needles:
            if contains(path, needle):
                leaks.append((label, path))
    if leaks:
        for label, path in leaks:
            sys.stderr.write("secret leak: %s found in %s\n" % (label, path))
        sys.exit(1)


COMMANDS = {
    "ready": command_ready,
    "health": command_health,
    "run": command_run,
    "models": command_models,
    "subscriptions": command_subscriptions,
    "keycreate": command_keycreate,
    "keylist": command_keylist,
    "admin-key-list": command_admin_key_list,
    "bootstrap-out": command_bootstrap_out,
    "validate": command_validate,
    "consumer-models": command_consumer_models,
    "chat": command_chat,
    "stream-reject": command_stream_reject,
    "http-status": command_http_status,
    "capture": command_capture,
    "audit": command_audit,
    "run-already": command_run_already,
    "container-inspect": command_container_inspect,
    "mode": command_mode,
    "get": command_get,
    "text-equals": command_text_equals,
    "leak": command_leak,
}


def main(argv):
    if len(argv) < 2 or argv[0] not in COMMANDS:
        sys.stderr.write("usage: checks.py <command> [args]...\n")
        return 2
    COMMANDS[argv[0]](argv[1:])
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
PY

    cat >"$HTTP_REQUEST" <<'PY'
import json
import os
import sys
import urllib.error
import urllib.request


def read_key(path):
    with open(path, "rb") as handle:
        value = handle.read()
    if value.endswith(b"\n"):
        value = value[:-1]
    if value.endswith(b"\r"):
        value = value[:-1]
    if not value or b"\x00" in value or b"\n" in value or b"\r" in value:
        raise ValueError("invalid key file")
    return value.decode("ascii")


def main(argv):
    if len(argv) != 8:
        sys.stderr.write(
            "usage: http_request.py METHOD URL AUTH KEYFILE BODYFILE OUTBODY OUTSTATUS\n"
        )
        return 2
    method, url, auth, keyfile, bodyfile, outbody, outstatus = argv[1:]
    headers = {
        "Accept": "application/json",
        "Cache-Control": "no-store",
        "User-Agent": "praxis-poc-demo/1.0",
    }
    if auth == "bearer":
        headers["Authorization"] = "Bearer " + read_key(keyfile)
    elif auth == "x-api-key":
        headers["x-api-key"] = read_key(keyfile)
    elif auth != "none":
        sys.stderr.write("invalid auth mode\n")
        return 2
    data = None
    if bodyfile:
        with open(bodyfile, "rb") as handle:
            data = handle.read()
        headers["Content-Type"] = "application/json"
    request = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        timeout = float(os.environ.get("DEMO_HTTP_TIMEOUT", "15"))
        with urllib.request.urlopen(request, timeout=timeout) as response:
            status = response.status
            body = response.read()
    except urllib.error.HTTPError as error:
        status = error.code
        body = error.read()
    except Exception as error:
        status = 0
        body = json.dumps(
            {"error": {"code": "request_failed", "message": type(error).__name__}}
        ).encode("utf-8")
    with open(outbody, "wb") as handle:
        handle.write(body)
    with open(outstatus, "w", encoding="utf-8") as handle:
        handle.write(str(status) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
PY

    cat >"$VERIFIED_STOP" <<'PY'
import datetime
import json
import os
import re
import signal
import subprocess
import sys
import time


def fail(message):
    sys.stderr.write("verified-stop: %s\n" % message)
    sys.exit(1)


def scalars(value, path=""):
    if isinstance(value, dict):
        for key, child in value.items():
            child_path = "%s.%s" % (path, key) if path else str(key)
            yield child_path, str(key), child
            for item in scalars(child, child_path):
                yield item
    elif isinstance(value, list):
        for index, child in enumerate(value):
            child_path = "%s[%d]" % (path, index)
            yield child_path, "", child
            for item in scalars(child, child_path):
                yield item


def process_alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    if os.path.isdir("/proc"):
        try:
            with open("/proc/%d/stat" % pid, "rb") as handle:
                data = handle.read()
            end = data.rfind(b")")
            fields = data[end + 2:].split()
            if fields and fields[0] == b"Z":
                return False
        except OSError:
            pass
    return True


def linux_start(pid):
    try:
        with open("/proc/%d/stat" % pid, "rb") as handle:
            data = handle.read()
        end = data.rfind(b")")
        fields = data[end + 2:].split()
        ticks = int(fields[19])
        boot_time = None
        with open("/proc/stat", "r", encoding="utf-8") as handle:
            for line in handle:
                if line.startswith("btime "):
                    boot_time = int(line.split()[1])
                    break
        hz = os.sysconf("SC_CLK_TCK")
        epoch = None if boot_time is None else boot_time + ticks / float(hz)
        return ticks, epoch
    except (OSError, ValueError, IndexError):
        return None, None


def ps_start(pid):
    try:
        output = subprocess.check_output(
            ["ps", "-p", str(pid), "-o", "lstart="],
            stderr=subprocess.DEVNULL,
            timeout=5,
            env=dict(os.environ, LC_ALL="C"),
        )
        return " ".join(output.decode("utf-8", "replace").split())
    except Exception:
        return None


def ps_command(pid):
    try:
        output = subprocess.check_output(
            ["ps", "-p", str(pid), "-o", "command="],
            stderr=subprocess.DEVNULL,
            timeout=5,
            env=dict(os.environ, LC_ALL="C"),
        )
        return output.decode("utf-8", "replace")
    except Exception:
        return ""


def parse_time(value):
    value = value.strip()
    if not value:
        return None
    try:
        return datetime.datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()
    except ValueError:
        pass
    for fmt in (
        "%a %b %d %H:%M:%S %Y",
        "%a %d %b %H:%M:%S %Y",
        "%Y-%m-%d %H:%M:%S",
        "%Y-%m-%dT%H:%M:%S",
    ):
        try:
            return time.mktime(time.strptime(value, fmt))
        except ValueError:
            pass
    return None


def numeric_matches(number, ticks, epoch):
    if isinstance(number, bool):
        return False
    if not isinstance(number, (int, float)):
        return False
    value = float(number)
    if value > 1e17:
        value /= 1e9
    elif value > 1e14:
        value /= 1e6
    elif value > 1e11:
        value /= 1e3
    if value > 1e8:
        return epoch is not None and abs(value - epoch) <= 2.0
    if ticks is not None and int(number) == int(ticks):
        return True
    return False


def candidate_matches(value, ticks, epoch, ps_text):
    if isinstance(value, bool):
        return False
    if isinstance(value, (int, float)):
        return numeric_matches(value, ticks, epoch)
    if not isinstance(value, str):
        return False
    text = value.strip()
    if not text:
        return False
    if ps_text and " ".join(text.split()) == ps_text:
        return True
    if re.fullmatch(r"[0-9]+", text):
        return numeric_matches(int(text), ticks, epoch)
    parsed = parse_time(text)
    if parsed is not None and epoch is not None:
        return abs(parsed - epoch) <= 2.0
    if ":" in text:
        suffix = text.rsplit(":", 1)[1]
        if re.fullmatch(r"[0-9]+", suffix):
            return numeric_matches(int(suffix), ticks, epoch)
    return False


def main(argv):
    force = False
    args = list(argv[1:])
    if args and args[0] == "--force":
        force = True
        args = args[1:]
    if len(args) != 4:
        fail("usage: verified_stop.py [--force] PIDFILE STATE_DIR TENANT INSTANCE")
    pidfile, state_dir, tenant, instance = args
    try:
        with open(pidfile, "r", encoding="utf-8") as handle:
            record = json.load(handle)
    except Exception as error:
        fail("cannot read pid record (%s)" % type(error).__name__)
    expect_pid = record.get("pid") if isinstance(record, dict) else None
    if not isinstance(expect_pid, int) or isinstance(expect_pid, bool) or expect_pid <= 1:
        fail("pid record has invalid pid")
    pid = expect_pid
    if not process_alive(pid):
        fail("recorded process is not running")

    entries = list(scalars(record))
    strings = [value for _path, _key, value in entries if isinstance(value, str)]
    expected_state = os.path.realpath(state_dir)
    expected_config = os.path.join(expected_state, "config", "praxis.yaml")
    paths = set()
    for value in strings:
        if value.startswith("/"):
            paths.add(os.path.realpath(value))
    if expected_state not in paths:
        fail("pid record state directory mismatch")
    if expected_config not in strings and os.path.realpath(expected_config) not in paths:
        fail("pid record config path mismatch")
    if tenant not in strings or instance not in strings:
        fail("pid record tenant/instance mismatch")

    runtime_path = os.path.join(expected_state, "runtime.json")
    if os.path.isfile(runtime_path):
        try:
            with open(runtime_path, "r", encoding="utf-8") as handle:
                runtime = json.load(handle)
            runtime_id = runtime.get("runtime_id")
            if isinstance(runtime_id, str) and runtime_id:
                if runtime_id not in strings:
                    fail("pid record runtime id mismatch")
        except (OSError, ValueError):
            fail("cannot read runtime state")

    command = ps_command(pid)
    raw_state = os.path.abspath(state_dir)
    raw_config = os.path.join(raw_state, "config", "praxis.yaml")
    command_paths = {expected_state, expected_config, raw_state, raw_config}
    if not any(path and path in command for path in command_paths):
        fail("live process command does not belong to this state directory")

    ticks, epoch = linux_start(pid)
    ps_text = ps_start(pid)
    if epoch is None and ps_text:
        # macOS has no procfs; derive the epoch from ps(1) so ISO/numeric
        # start tokens can still be checked against the live process.
        epoch = parse_time(ps_text)
    candidates = []
    for path, key, value in entries:
        lowered = (path + "." + key).lower()
        if "start" in lowered or "boot" in lowered or "procstart" in lowered:
            if isinstance(value, (str, int, float)) and not isinstance(value, bool):
                candidates.append(value)
    if not candidates:
        fail("pid record has no process-start identity")
    if not any(candidate_matches(value, ticks, epoch, ps_text) for value in candidates):
        fail("process-start identity mismatch (possible PID reuse)")

    try:
        os.kill(pid, signal.SIGTERM)
    except ProcessLookupError:
        return 0
    deadline = time.time() + 10
    while time.time() < deadline:
        if not process_alive(pid):
            print("verified-stop: stopped pid %d" % pid)
            return 0
        time.sleep(0.1)
    if not force:
        fail("process did not stop after SIGTERM")
    try:
        os.kill(pid, signal.SIGKILL)
    except ProcessLookupError:
        return 0
    deadline = time.time() + 5
    while time.time() < deadline:
        if not process_alive(pid):
            print("verified-stop: killed pid %d" % pid)
            return 0
        time.sleep(0.1)
    fail("process did not stop after SIGKILL")


if __name__ == "__main__":
    main(sys.argv)
PY
}

write_helpers

# ---------------------------------------------------------------------------
# Generic helpers
# ---------------------------------------------------------------------------
check() {
    python3 "$CHECKS" "$@" || fail "assertion failed: $*"
}

json_get() {
    python3 "$CHECKS" get "$1" "$2" || fail "missing JSON field $2 in $1"
}

json_get_opt() {
    python3 "$CHECKS" get "$1" "$2" 2>/dev/null || true
}

run_cli() {
    CLI_SEQ=$((CLI_SEQ + 1))
    tag=$(printf '%02d' "$CLI_SEQ")
    LAST_OUT=$OUT/cli-$tag.stdout
    LAST_ERR=$OUT/cli-$tag.stderr
    printf 'praxis %s\n' "$*" >>"$OUT/commands.log"
    log "praxis $*"
    set +e
    "$CLI" --config-dir "$PRAXIS_CONFIG_DIR" "$@" >"$LAST_OUT" 2>"$LAST_ERR"
    rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        fail "praxis $* exited $rc (stdout $LAST_OUT, stderr $LAST_ERR)"
    fi
}

expect_exit() {
    expected=$1
    name=$2
    shift 2
    LAST_OUT=$OUT/$name.stdout
    LAST_ERR=$OUT/$name.stderr
    printf 'praxis %s\n' "$*" >>"$OUT/commands.log"
    set +e
    "$CLI" --config-dir "$PRAXIS_CONFIG_DIR" "$@" >"$LAST_OUT" 2>"$LAST_ERR"
    rc=$?
    set -e
    if [ "$rc" -ne "$expected" ]; then
        fail "$name: expected exit $expected, got $rc (stderr $LAST_ERR)"
    fi
}

http_request() {
    method=$1
    url=$2
    auth=$3
    keyfile=$4
    bodyfile=$5
    outbody=$6
    outstatus=$7
    DEMO_HTTP_TIMEOUT="$DEMO_HTTP_TIMEOUT" python3 "$HTTP_REQUEST" \
        "$method" "$url" "$auth" "$keyfile" "$bodyfile" \
        "$outbody" "$outstatus" || \
        fail "HTTP helper failed for $method $url"
}

stop_host_verified() {
    python3 "$VERIFIED_STOP" "$1" "$STATE_DIR" tenant-a gateway-a
}

resolve_engine() {
    if [ -n "$ENGINE_OVERRIDE" ]; then
        ENGINE=$ENGINE_OVERRIDE
    elif command -v podman >/dev/null 2>&1; then
        ENGINE=podman
    elif command -v docker >/dev/null 2>&1; then
        ENGINE=docker
    else
        fail "container mode requires podman or docker"
    fi
    case "$ENGINE" in
        podman|docker) ;;
        *) fail "invalid container engine: $ENGINE" ;;
    esac
    command -v "$ENGINE" >/dev/null 2>&1 || fail "$ENGINE is not installed"
}

build_artifacts() {
    [ -n "$AI_WORKTREE" ] || fail "--build requires --ai-worktree"
    [ -f "$AI_WORKTREE/Cargo.toml" ] || fail "not an AI worktree: $AI_WORKTREE"
    command -v cargo >/dev/null 2>&1 || fail "cargo is required for --build"
    target_dir=${CARGO_TARGET_DIR:-$AI_WORKTREE/target}

    if [ "$MODE" = host ]; then
        log "building praxis CLI and praxis-ai (host, store-sqlite)"
        (
            cd "$AI_WORKTREE"
            cargo build -p praxis-ai-cli -p praxis-ai-proxy \
                --features praxis-ai-proxy/store-sqlite
        ) || fail "cargo build failed"
        if [ "$CLI_EXPLICIT" -eq 0 ]; then
            CLI=$target_dir/debug/praxis
        fi
        if [ "$AI_EXPLICIT" -eq 0 ]; then
            AI_BIN=$target_dir/debug/praxis-ai
        fi
    else
        if [ "$CLI_EXPLICIT" -eq 0 ]; then
            log "building praxis CLI"
            (
                cd "$AI_WORKTREE"
                cargo build -p praxis-ai-cli
            ) || fail "cargo build of the CLI failed"
            CLI=$target_dir/debug/praxis
        fi
        log "building container image $IMAGE"
        "$ENGINE" build \
            --build-arg PRAXIS_AI_FEATURES=full,openai-all,store-sqlite \
            -t "$IMAGE" -f "$AI_WORKTREE/Containerfile" "$AI_WORKTREE" || \
            fail "container image build failed"
    fi
}

resolve_artifacts() {
    if [ "$BUILD" -eq 1 ]; then
        if [ "$MODE" = container ]; then
            resolve_engine
        fi
        build_artifacts
    fi

    if [ -z "$CLI" ]; then
        if command -v praxis >/dev/null 2>&1; then
            CLI=$(command -v praxis)
        elif [ -n "$AI_WORKTREE" ] && [ -x "$AI_WORKTREE/target/debug/praxis" ]; then
            CLI=$AI_WORKTREE/target/debug/praxis
        else
            fail "praxis CLI not found; pass --cli/--ai-worktree/--build (see README.md)"
        fi
    fi
    [ -x "$CLI" ] || fail "praxis CLI is not executable: $CLI"
    CLI=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$CLI")

    if [ "$MODE" = host ]; then
        if [ -z "$AI_BIN" ]; then
            sibling=$(dirname "$CLI")/praxis-ai
            if [ -x "$sibling" ]; then
                AI_BIN=$sibling
            elif command -v praxis-ai >/dev/null 2>&1; then
                AI_BIN=$(command -v praxis-ai)
            elif [ -n "$AI_WORKTREE" ] && \
                    [ -x "$AI_WORKTREE/target/debug/praxis-ai" ]; then
                AI_BIN=$AI_WORKTREE/target/debug/praxis-ai
            else
                fail "praxis-ai binary not found; pass --binary/--ai-worktree/--build"
            fi
        fi
        [ -x "$AI_BIN" ] || fail "praxis-ai is not executable: $AI_BIN"
        AI_BIN=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$AI_BIN")
    fi
}

# ---------------------------------------------------------------------------
# Cleanup: children, containers, volumes, and temporary directories.
# ---------------------------------------------------------------------------
discover_container_state() {
    [ -f "$STATE_DIR/runtime.json" ] || return 0
    if [ -z "$CONTAINER_NAME" ]; then
        CONTAINER_NAME=$(json_get_opt "$STATE_DIR/runtime.json" container.name)
    fi
    if [ -z "$VOLUME_NAME" ]; then
        VOLUME_NAME=$(json_get_opt "$STATE_DIR/runtime.json" container.volume)
    fi
}

cleanup() {
    rc=$?
    if [ "$CLEANED" -eq 1 ]; then
        exit "$rc"
    fi
    CLEANED=1
    set +e

    if [ -n "$MOCK_PID" ] && kill -0 "$MOCK_PID" 2>/dev/null; then
        kill -TERM "$MOCK_PID" 2>/dev/null
        count=0
        while kill -0 "$MOCK_PID" 2>/dev/null && [ "$count" -lt 30 ]; do
            sleep 0.1
            count=$((count + 1))
        done
        if kill -0 "$MOCK_PID" 2>/dev/null; then
            kill -KILL "$MOCK_PID" 2>/dev/null
        fi
        wait "$MOCK_PID" 2>/dev/null
    fi

    if [ -z "$HOST_PID_FILE" ] && [ -f "$STATE_DIR/run/praxis-ai.pid" ]; then
        HOST_PID_FILE=$STATE_DIR/run/praxis-ai.pid
    fi
    if [ -n "$HOST_PID_FILE" ] && [ -f "$HOST_PID_FILE" ]; then
        python3 "$VERIFIED_STOP" --force "$HOST_PID_FILE" \
            "$STATE_DIR" tenant-a gateway-a >/dev/null 2>&1
    fi

    if [ "$MODE" = container ]; then
        if [ -z "$ENGINE" ]; then
            if command -v podman >/dev/null 2>&1; then
                ENGINE=podman
            elif command -v docker >/dev/null 2>&1; then
                ENGINE=docker
            fi
        fi
        discover_container_state
        if [ -n "$ENGINE" ]; then
            if [ -n "$CONTAINER_NAME" ]; then
                "$ENGINE" rm -f "$CONTAINER_NAME" >/dev/null 2>&1
            fi
            if [ -n "$VOLUME_NAME" ]; then
                "$ENGINE" volume rm -f "$VOLUME_NAME" >/dev/null 2>&1
            fi
        fi
    fi

    if [ "$KEEP" -eq 1 ]; then
        log "preserved workspace: $WORK"
        if [ "$STATE_IS_EXPLICIT" -eq 1 ]; then
            log "preserved explicit state dir: $STATE_DIR"
        fi
    else
        case "$WORK" in
            "${TMPDIR:-/tmp}"/praxis-poc-demo.*) rm -rf "$WORK" ;;
            *) log "refusing to remove unexpected workspace: $WORK" ;;
        esac
        if [ "$STATE_IS_EXPLICIT" -eq 0 ]; then
            case "$STATE_DIR" in
                "${TMPDIR:-/tmp}"/praxis-poc-demo.*) rm -rf "$STATE_DIR" ;;
            esac
        fi
    fi
    exit "$rc"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# ---------------------------------------------------------------------------
# Main flow
# ---------------------------------------------------------------------------
resolve_artifacts

log "using praxis CLI: $CLI"
if [ "$MODE" = host ]; then
    log "using praxis-ai binary: $AI_BIN"
else
    resolve_engine
    log "using container engine: $ENGINE"
fi

run_cli version

# Input provider token. It is generated before the mock starts and is later
# copied into managed state by `praxis init --upstream-token-file`.
python3 - "$UPSTREAM_TOKEN_INPUT" <<'PY' || fail "cannot generate upstream token"
import os
import secrets
import sys

path = sys.argv[1]
fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
with os.fdopen(fd, "w", encoding="utf-8") as handle:
    handle.write(secrets.token_urlsafe(32) + "\n")
PY

if [ "$MODE" = container ]; then
    MOCK_BIND=0.0.0.0
else
    MOCK_BIND=127.0.0.1
fi

log "starting stdlib mock upstream"
python3 "$SCRIPT_DIR/mock_upstream.py" \
    --bind "$MOCK_BIND" \
    --port 0 \
    --port-file "$WORK/mock.port" \
    --capture "$MOCK_CAPTURE" \
    --expected-token-file "$UPSTREAM_TOKEN_INPUT" \
    >"$OUT/mock.stdout" 2>"$OUT/mock.stderr" &
MOCK_PID=$!

deadline=$(($(date +%s) + 15))
while [ ! -s "$WORK/mock.port" ]; do
    if ! kill -0 "$MOCK_PID" 2>/dev/null; then
        fail "mock upstream exited before writing its port (see $OUT/mock.stderr)"
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
        fail "timed out waiting for the mock port file"
    fi
    sleep 0.05
done
MOCK_PORT=$(<"$WORK/mock.port")
case "$MOCK_PORT" in
    ''|*[!0-9]*) fail "mock wrote an invalid port" ;;
esac

if ! python3 - "$MOCK_PORT" <<'PY'
import json
import sys
import time
import urllib.request

port = int(sys.argv[1])
deadline = time.time() + 15
while True:
    try:
        with urllib.request.urlopen(
            "http://127.0.0.1:%d/health" % port, timeout=1
        ) as response:
            payload = json.loads(response.read().decode("utf-8"))
            if response.status == 200 and payload.get("status") == "ok":
                break
    except Exception:
        pass
    if time.time() >= deadline:
        raise SystemExit(1)
    time.sleep(0.05)
PY
then
    fail "mock upstream did not become healthy (see $OUT/mock.stderr)"
fi
log "mock upstream listening on 127.0.0.1:$MOCK_PORT"

if [ "$MODE" = container ]; then
    if [ -n "${DEMO_UPSTREAM_HOST:-}" ]; then
        UPSTREAM_HOST=$DEMO_UPSTREAM_HOST
    elif [ "$ENGINE" = podman ]; then
        UPSTREAM_HOST=host.containers.internal
    else
        UPSTREAM_HOST=host.docker.internal
    fi
else
    UPSTREAM_HOST=${DEMO_UPSTREAM_HOST:-127.0.0.1}
fi
INIT_ARGS=(
    init demo
    --mode "$MODE"
    --state-dir "$STATE_DIR"
    --tenant-id tenant-a
    --instance-id gateway-a
    --namespace ns
    --upstream-host "$UPSTREAM_HOST"
    --upstream-port "$MOCK_PORT"
    --upstream-token-file "$UPSTREAM_TOKEN_INPUT"
    --model-id model-a
    --target-model provider/model-a
    --admin-port 0
    --consumer-port 0
)
if [ "$MODE" = host ]; then
    INIT_ARGS+=(--binary "$AI_BIN")
else
    INIT_ARGS+=(--runtime "$ENGINE" --image "$IMAGE")
fi
run_cli "${INIT_ARGS[@]}"

run_cli config current-context
check text-equals "$LAST_OUT" demo
run_cli config get-contexts --json

RUN_ARGS=(run --mode "$MODE" --timeout "${DEMO_TIMEOUT}s")
if [ "$MODE" = host ]; then
    RUN_ARGS+=(--binary "$AI_BIN")
else
    RUN_ARGS+=(--runtime "$ENGINE" --image "$IMAGE")
fi
run_cli "${RUN_ARGS[@]}" --json
RUN_JSON=$LAST_OUT
check run "$RUN_JSON" "$MODE"
ADMIN_URL=$(json_get "$RUN_JSON" admin_url)
CONSUMER_URL=$(json_get "$RUN_JSON" consumer_url)
ADMIN_URL=${ADMIN_URL%/}
CONSUMER_URL=${CONSUMER_URL%/}
if [ "$MODE" = host ]; then
    HOST_PID_FILE=$(json_get "$RUN_JSON" host.pid_file)
    HOST_PID=$(json_get "$RUN_JSON" host.pid)
else
    CONTAINER_NAME=$(json_get "$RUN_JSON" container.name)
    VOLUME_NAME=$(json_get "$RUN_JSON" container.volume)
fi
log "admin URL: $ADMIN_URL"
log "consumer URL: $CONSUMER_URL"

run_cli ready --json
READY_JSON=$LAST_OUT
check ready "$READY_JSON" pre
run_cli health --json
check health "$LAST_OUT"

log "bootstrapping the first admin key"
run_cli admin bootstrap --name demo-admin
BOOTSTRAP_OUT=$LAST_OUT
check mode "$ADMIN_KEY_FILE" 600
check bootstrap-out "$BOOTSTRAP_OUT" "$ADMIN_KEY_FILE"
run_cli ready --json
READY_JSON=$LAST_OUT
check ready "$READY_JSON" post
run_cli admin keys list --json
check admin-key-list "$LAST_OUT" "$ADMIN_KEY_FILE"
run_cli config get-contexts --json

log "creating and validating a consumer key"
run_cli keys create \
    --username alice \
    --group ml \
    --subscription ns/demo-subscription \
    --id demokey \
    --output "$CONSUMER_KEY_FILE" \
    --json
KEY_CREATE_OUT=$LAST_OUT
check mode "$CONSUMER_KEY_FILE" 600
check keycreate "$KEY_CREATE_OUT" "$CONSUMER_KEY_FILE"
run_cli keys validate --key-file "$CONSUMER_KEY_FILE" --json
check validate "$LAST_OUT" true
run_cli keys list --json
check keylist "$LAST_OUT"

run_cli models list --json
check models "$LAST_OUT"
run_cli subscriptions list --json
check subscriptions "$LAST_OUT"

log "calling consumer model discovery (Authorization and x-api-key)"
http_request GET "$CONSUMER_URL/v1/models" bearer "$CONSUMER_KEY_FILE" "" \
    "$OUT/consumer-models.json" "$OUT/consumer-models.status"
check http-status "$OUT/consumer-models.status" 200
check consumer-models "$OUT/consumer-models.json"
http_request GET "$CONSUMER_URL/v1/models" x-api-key "$CONSUMER_KEY_FILE" "" \
    "$OUT/consumer-models-x-api-key.json" "$OUT/consumer-models-x-api-key.status"
check http-status "$OUT/consumer-models-x-api-key.status" 200
check consumer-models "$OUT/consumer-models-x-api-key.json"
http_request GET "$CONSUMER_URL/v1/models" none "" "" \
    "$OUT/consumer-models-anonymous.json" "$OUT/consumer-models-anonymous.status"
check http-status "$OUT/consumer-models-anonymous.status" 401

cat >"$WORK/chat-request.json" <<'JSON'
{"model":"model-a-alias","messages":[{"role":"user","content":"ping"}],"stream":false}
JSON
cat >"$WORK/chat-stream-request.json" <<'JSON'
{"model":"model-a-alias","messages":[{"role":"user","content":"ping"}],"stream":true}
JSON

log "calling buffered chat through the consumer listener"
http_request POST "$CONSUMER_URL/v1/chat/completions" bearer "$CONSUMER_KEY_FILE" \
    "$WORK/chat-request.json" "$OUT/chat-response.json" "$OUT/chat.status"
check chat "$OUT/chat-response.json" "$OUT/chat.status"
check capture "$MOCK_CAPTURE"

log "verifying streaming is rejected before it reaches the mock"
capture_lines_before=$(wc -l <"$MOCK_CAPTURE")
http_request POST "$CONSUMER_URL/v1/chat/completions" bearer "$CONSUMER_KEY_FILE" \
    "$WORK/chat-stream-request.json" "$OUT/chat-stream-response.json" \
    "$OUT/chat-stream.status"
check stream-reject "$OUT/chat-stream-response.json" "$OUT/chat-stream.status"
capture_lines_after=$(wc -l <"$MOCK_CAPTURE")
[ "$capture_lines_before" = "$capture_lines_after" ] || \
    fail "streaming request reached the mock upstream"

log "restarting the gateway to verify persistence"
run_cli ready --json
PRE_RESTART_JSON=$LAST_OUT
check ready "$PRE_RESTART_JSON" post
PRE_RESTART_REVISION=$(json_get "$PRE_RESTART_JSON" revision)
if [ "$MODE" = host ]; then
    stop_host_verified "$HOST_PID_FILE"
    run_cli "${RUN_ARGS[@]}" --json
    RUN_JSON=$LAST_OUT
    check run "$RUN_JSON" host
    HOST_PID_FILE=$(json_get "$RUN_JSON" host.pid_file)
    HOST_PID=$(json_get "$RUN_JSON" host.pid)
    EXPECTED_IDENTITY=$HOST_PID
else
    "$ENGINE" stop "$CONTAINER_NAME" >"$OUT/container-stop.stdout" \
        2>"$OUT/container-stop.stderr" || fail "failed to stop $CONTAINER_NAME"
    run_cli "${RUN_ARGS[@]}" --json
    RUN_JSON=$LAST_OUT
    check run "$RUN_JSON" container
    [ "$(json_get "$RUN_JSON" container.name)" = "$CONTAINER_NAME" ] || \
        fail "container name changed across restart"
    [ "$(json_get "$RUN_JSON" container.volume)" = "$VOLUME_NAME" ] || \
        fail "container volume changed across restart"
    EXPECTED_IDENTITY=$CONTAINER_NAME
fi
POST_RESTART_REVISION=$(json_get "$RUN_JSON" revision)
[ "$POST_RESTART_REVISION" -ge "$PRE_RESTART_REVISION" ] || \
    fail "resource revision went backwards across restart"

run_cli ready --json
check ready "$LAST_OUT" post
run_cli admin keys list --json
check admin-key-list "$LAST_OUT" "$ADMIN_KEY_FILE"
run_cli keys list --json
check keylist "$LAST_OUT"
http_request GET "$CONSUMER_URL/v1/models" bearer "$CONSUMER_KEY_FILE" "" \
    "$OUT/consumer-models-after-restart.json" \
    "$OUT/consumer-models-after-restart.status"
check http-status "$OUT/consumer-models-after-restart.status" 200
check consumer-models "$OUT/consumer-models-after-restart.json"
http_request POST "$CONSUMER_URL/v1/chat/completions" bearer "$CONSUMER_KEY_FILE" \
    "$WORK/chat-request.json" "$OUT/chat-after-restart.json" \
    "$OUT/chat-after-restart.status"
check chat "$OUT/chat-after-restart.json" "$OUT/chat-after-restart.status"

log "checking that a healthy run is adopted, not duplicated"
run_cli "${RUN_ARGS[@]}" --json
check run-already "$LAST_OUT" "$MODE" "$EXPECTED_IDENTITY"
if [ "$MODE" = host ]; then
    HOST_PID_FILE=$(json_get "$LAST_OUT" host.pid_file)
    HOST_PID=$(json_get "$LAST_OUT" host.pid)
fi

log "revoking the consumer key"
run_cli keys revoke demokey
expect_exit 3 validate-revoked keys validate --key-file "$CONSUMER_KEY_FILE" --json
check validate "$LAST_OUT" false revoked
http_request GET "$CONSUMER_URL/v1/models" bearer "$CONSUMER_KEY_FILE" "" \
    "$OUT/consumer-models-revoked.json" "$OUT/consumer-models-revoked.status"
check http-status "$OUT/consumer-models-revoked.status" 401
http_request POST "$CONSUMER_URL/v1/chat/completions" bearer "$CONSUMER_KEY_FILE" \
    "$WORK/chat-request.json" "$OUT/chat-revoked.json" "$OUT/chat-revoked.status"
check http-status "$OUT/chat-revoked.status" 401
run_cli audit list --action api_key.revoke --json
check audit "$LAST_OUT"

log "checking explicitly unsupported aspirational commands"
expect_exit 2 unsupported-owner \
    keys create --username alice --subscription ns/demo-subscription \
    --owner alice
expect_exit 2 unsupported-expires-in \
    keys create --username alice --subscription ns/demo-subscription \
    --expires-in 90d
expect_exit 2 unsupported-subscriptions-create \
    subscriptions create demo --token-limit "1M/24h"
expect_exit 2 unsupported-models-register \
    models register --name model-a
expect_exit 2 unsupported-tenants tenants list
expect_exit 2 unsupported-deploy deploy

# Capture container evidence while the container still exists.
if [ "$MODE" = container ]; then
    "$ENGINE" logs "$CONTAINER_NAME" >"$OUT/container.log" 2>&1 || true
    "$ENGINE" inspect "$CONTAINER_NAME" >"$OUT/container-inspect.json" \
        2>"$OUT/container-inspect.stderr" || \
        fail "cannot inspect serving container"
    check container-inspect "$OUT/container-inspect.json" "$VOLUME_NAME"
fi

log "checking owner-only file modes"
check mode "$UPSTREAM_TOKEN_INPUT" 600
check mode "$WORK/mock.port" 600
check mode "$MOCK_CAPTURE" 600
check mode "$PRAXIS_CONFIG_DIR" 700
check mode "$PRAXIS_CONFIG_DIR/config.yaml" 600
check mode "$STATE_DIR" 700
check mode "$STATE_DIR/config" 700
check mode "$STATE_DIR/config/praxis.yaml" 600
check mode "$STATE_DIR/init" 700
check mode "$STATE_DIR/init/resources.yaml" 600
check mode "$STATE_DIR/secrets" 700
check mode "$STATE_DIR/secrets/bootstrap-token" 600
check mode "$STATE_DIR/secrets/upstream-token" 600
check mode "$STATE_DIR/credentials" 700
check mode "$ADMIN_KEY_FILE" 600
check mode "$CONSUMER_KEY_FILE" 600
check mode "$STATE_DIR/runtime.json" 600
check mode "$STATE_DIR/initialized.json" 600
if [ -f "$STATE_DIR/logs/praxis-ai.log" ]; then
    check mode "$STATE_DIR/logs" 700
    check mode "$STATE_DIR/logs/praxis-ai.log" 600
fi
if [ -f "$STATE_DIR/logs/init.log" ]; then
    check mode "$STATE_DIR/logs/init.log" 600
fi
if [ "$MODE" = host ]; then
    check mode "$HOST_PID_FILE" 600
fi

log "scanning CLI output, logs, state, mock capture, and SQLite for secrets"
LEAK_TARGETS=(
    "$OUT"
    "$PRAXIS_CONFIG_DIR"
    "$MOCK_CAPTURE"
    "$STATE_DIR/runtime.json"
    "$STATE_DIR/initialized.json"
    "$STATE_DIR/config/praxis.yaml"
    "$STATE_DIR/init/resources.yaml"
)
[ -d "$STATE_DIR/logs" ] && LEAK_TARGETS+=("$STATE_DIR/logs")
[ -f "$STATE_DIR/bootstrap-pending.json" ] && \
    LEAK_TARGETS+=("$STATE_DIR/bootstrap-pending.json")
[ -f "$HOST_PID_FILE" ] && LEAK_TARGETS+=("$HOST_PID_FILE")
for database_file in "$STATE_DIR"/data/resources.db "$STATE_DIR"/data/resources.db-wal \
        "$STATE_DIR"/data/resources.db-shm; do
    [ -f "$database_file" ] && LEAK_TARGETS+=("$database_file")
done
LEAK_ARGS=(
    leak
    --secret "bootstrap_token=$STATE_DIR/secrets/bootstrap-token"
    --secret "admin_key=$ADMIN_KEY_FILE"
    --secret "consumer_key=$CONSUMER_KEY_FILE"
    --secret "upstream_token=$UPSTREAM_TOKEN_INPUT"
)
for target in "${LEAK_TARGETS[@]}"; do
    LEAK_ARGS+=(--target "$target")
done
check "${LEAK_ARGS[@]}"

log "PASS: standalone PoC demo ($MODE)"
if [ "$KEEP" -eq 1 ]; then
    log "workspace retained at $WORK"
    log "admin key: $ADMIN_KEY_FILE"
    log "consumer key: $CONSUMER_KEY_FILE"
fi
exit 0
