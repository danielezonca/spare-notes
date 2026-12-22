#!/usr/bin/env bash
# Build all artifacts needed by the standalone PoC demo.
#
# The default sources are the public fork branches that carry the PoC changes.
# Builds happen in disposable private checkouts; the caller's worktrees and
# canonical clones are never modified.
#
# Bash 3.2 compatible (macOS system bash). No associative arrays, mapfile,
# ${var,,}, |&, or wait -n.

set -euo pipefail
umask 022

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)

DEFAULT_AI_REPO=https://github.com/danielezonca/ai.git
DEFAULT_AI_REF=poc/standalone-cli
DEFAULT_PRAXIS_REPO=https://github.com/danielezonca/praxis.git
DEFAULT_PRAXIS_REF=poc/identity
DEFAULT_MAAS_REPO=https://github.com/danielezonca/models-as-a-service.git
DEFAULT_MAAS_REF=poc/shadow-adapter
DEFAULT_IMAGE=praxis-ai:demo

AI_REPO=${PRAXIS_POC_AI_REPO:-$DEFAULT_AI_REPO}
AI_REF=${PRAXIS_POC_AI_REF:-$DEFAULT_AI_REF}
PRAXIS_REPO=${PRAXIS_POC_PRAXIS_REPO:-$DEFAULT_PRAXIS_REPO}
PRAXIS_REF=${PRAXIS_POC_PRAXIS_REF:-$DEFAULT_PRAXIS_REF}
MAAS_REPO=${PRAXIS_POC_MAAS_REPO:-$DEFAULT_MAAS_REPO}
MAAS_REF=${PRAXIS_POC_MAAS_REF:-$DEFAULT_MAAS_REF}
BUILD_ROOT=${PRAXIS_POC_BUILD_DIR:-$SCRIPT_DIR/.build}
CACHE_DIR=${PRAXIS_POC_CACHE_DIR:-}
IMAGE=${PRAXIS_IMAGE:-$DEFAULT_IMAGE}
CARGO_BIN=${CARGO:-cargo}
GO_BIN=${GO:-go}
WITH_IMAGE=0
ENGINE=

# A cargo path outside PATH (for example a Homebrew rustup wrapper) still
# needs its sibling rustc/rustup shims when cargo spawns the compiler.
case "$CARGO_BIN" in
    */*)
        cargo_bin_dir=$(CDPATH= cd -- "$(dirname -- "$CARGO_BIN")" && pwd)
        case ":$PATH:" in
            *":$cargo_bin_dir:"*) ;;
            *) PATH=$cargo_bin_dir:$PATH; export PATH ;;
        esac
        ;;
esac

log() {
    printf '[build-all] %s\n' "$*"
}

warn() {
    printf '[build-all] WARNING: %s\n' "$*" >&2
}

die() {
    printf '[build-all] ERROR: %s\n' "$*" >&2
    exit 1
}

usage() {
    cat <<EOF
Usage: ./build-all.sh [options]

Clone/update the PoC source branches and build the standalone demo artifacts.
The default build root is poc-standalone/.build (gitignored).

Source options (environment overrides in parentheses):
  --ai-repo URL         AI CLI/server repo (PRAXIS_POC_AI_REPO)
                        default: $DEFAULT_AI_REPO
  --ai-ref REF          AI branch/tag/commit (PRAXIS_POC_AI_REF)
                        default: $DEFAULT_AI_REF
  --praxis-repo URL     Praxis core repo (PRAXIS_POC_PRAXIS_REPO)
                        default: $DEFAULT_PRAXIS_REPO
  --praxis-ref REF      Praxis branch/tag/commit (PRAXIS_POC_PRAXIS_REF)
                        default: $DEFAULT_PRAXIS_REF
  --maas-repo URL       MaaS repo (PRAXIS_POC_MAAS_REPO)
                        default: $DEFAULT_MAAS_REPO
  --maas-ref REF        MaaS branch/tag/commit (PRAXIS_POC_MAAS_REF)
                        default: $DEFAULT_MAAS_REF

Build options:
  --work-dir DIR        Private checkouts, binaries, and env.sh
                        (PRAXIS_POC_BUILD_DIR; default: <poc-standalone>/.build)
  --cache-dir DIR       Cargo target/cache root (PRAXIS_POC_CACHE_DIR;
                        default: <work-dir>/cache)
  --with-image          Also build the demo container image
  --skip-image          Do not build the container image (default)
  --image IMAGE         Image tag for --with-image (PRAXIS_IMAGE;
                        default: $DEFAULT_IMAGE)
  -h, --help            Show this help

Other environment:
  CARGO                 cargo binary (default: cargo)
  GO                    go binary (default: go)
  CARGO_TARGET_DIR      Cargo target dir; honored for both Rust builds
  PRAXIS_CARGO_TARGET_DIR
                        Optional separate target dir for the identity test
  CONTAINER_ENGINE      podman or docker for --with-image (auto-detected)
  PRAXIS_IMAGE_BUILD_ARGS
                        Extra podman/docker build arguments for --with-image,
                        for example:
                        --build-arg CARGO_PROFILE_RELEASE_LTO=false

Outputs:
  <work-dir>/bin/praxis
  <work-dir>/bin/praxis-ai
  <work-dir>/bin/shadow-adapter
  <work-dir>/env.sh          Source this to use the artifacts

The script is safe to rerun. It writes env.sh atomically and replaces the
copied binaries only after successful builds.
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --ai-repo)
            [ $# -ge 2 ] || { echo "missing value for $1" >&2; exit 2; }
            AI_REPO=$2
            shift 2
            ;;
        --ai-ref)
            [ $# -ge 2 ] || { echo "missing value for $1" >&2; exit 2; }
            AI_REF=$2
            shift 2
            ;;
        --praxis-repo)
            [ $# -ge 2 ] || { echo "missing value for $1" >&2; exit 2; }
            PRAXIS_REPO=$2
            shift 2
            ;;
        --praxis-ref)
            [ $# -ge 2 ] || { echo "missing value for $1" >&2; exit 2; }
            PRAXIS_REF=$2
            shift 2
            ;;
        --maas-repo)
            [ $# -ge 2 ] || { echo "missing value for $1" >&2; exit 2; }
            MAAS_REPO=$2
            shift 2
            ;;
        --maas-ref)
            [ $# -ge 2 ] || { echo "missing value for $1" >&2; exit 2; }
            MAAS_REF=$2
            shift 2
            ;;
        --work-dir)
            [ $# -ge 2 ] || { echo "missing value for $1" >&2; exit 2; }
            BUILD_ROOT=$2
            shift 2
            ;;
        --cache-dir)
            [ $# -ge 2 ] || { echo "missing value for $1" >&2; exit 2; }
            CACHE_DIR=$2
            shift 2
            ;;
        --image)
            [ $# -ge 2 ] || { echo "missing value for $1" >&2; exit 2; }
            IMAGE=$2
            shift 2
            ;;
        --with-image)
            WITH_IMAGE=1
            shift
            ;;
        --skip-image)
            WITH_IMAGE=0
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

if [ -z "$CACHE_DIR" ]; then
    CACHE_DIR=$BUILD_ROOT/cache
fi

mkdir -p "$BUILD_ROOT/src" "$BUILD_ROOT/bin" "$CACHE_DIR"
BUILD_ROOT=$(CDPATH= cd -- "$BUILD_ROOT" && pwd)
CACHE_DIR=$(CDPATH= cd -- "$CACHE_DIR" && pwd)
SRC_ROOT=$BUILD_ROOT/src
BIN_DIR=$BUILD_ROOT/bin
ENV_FILE=$BUILD_ROOT/env.sh
AI_SRC=$SRC_ROOT/ai
PRAXIS_SRC=$SRC_ROOT/praxis
MAAS_SRC=$SRC_ROOT/maas

shell_quote() {
    # Single-quote a value for a POSIX shell, including embedded quotes.
    # Bash 3.2 parameter expansion; command substitution trims trailing
    # newlines, which is acceptable for paths and image names.
    local quoted
    quoted=${1//\'/\'\\\'\'}
    printf "'%s'" "$quoted"
}

require_command() {
    command -v "$1" >/dev/null 2>&1 || die "$2"
}

sync_checkout() {
    name=$1
    url=$2
    ref=$3
    dir=$4

    log "[$name] syncing $url @ $ref"
    if [ ! -d "$dir/.git" ]; then
        rm -rf "$dir"
        git clone --no-checkout "$url" "$dir" || \
            die "[$name] git clone failed"
    else
        git -C "$dir" remote set-url origin "$url"
    fi
    git -C "$dir" fetch --force --tags origin "$ref" || \
        die "[$name] cannot fetch $ref from $url"
    git -C "$dir" checkout --detach --force FETCH_HEAD >/dev/null || \
        die "[$name] cannot check out $ref"
    git -C "$dir" reset --hard -q FETCH_HEAD
    log "[$name] checked out $(git -C "$dir" rev-parse HEAD)"
}

cargo_lock_flag() {
    dir=$1
    name=$2
    if [ ! -f "$dir/Cargo.lock" ]; then
        warn "[$name] no Cargo.lock; building without --locked"
        return 0
    fi
    if (cd "$dir" && "$CARGO_BIN" metadata --locked --no-deps \
            --format-version 1 >/dev/null 2>&1); then
        printf '%s' '--locked'
    else
        warn "[$name] Cargo.lock is missing or needs updating; building without --locked"
    fi
}

resolve_engine() {
    if [ -n "${CONTAINER_ENGINE:-}" ]; then
        ENGINE=$CONTAINER_ENGINE
    elif command -v podman >/dev/null 2>&1; then
        ENGINE=podman
    elif command -v docker >/dev/null 2>&1; then
        ENGINE=docker
    else
        die "--with-image requires podman or docker (set CONTAINER_ENGINE)"
    fi
    case "$ENGINE" in
        podman|docker) ;;
        *) die "invalid CONTAINER_ENGINE: $ENGINE (expected podman or docker)" ;;
    esac
    command -v "$ENGINE" >/dev/null 2>&1 || \
        die "container engine not found: $ENGINE"
}

build_ai() {
    lock=$(cargo_lock_flag "$AI_SRC" ai)
    target=${CARGO_TARGET_DIR:-$CACHE_DIR/cargo-target/ai}

    log "[ai] building praxis CLI"
    (
        cd "$AI_SRC"
        CARGO_TARGET_DIR=$target "$CARGO_BIN" build $lock -p praxis-ai-cli
    ) || die "[ai] CLI build failed"

    log "[ai] building praxis-ai server (full,store-sqlite)"
    (
        cd "$AI_SRC"
        CARGO_TARGET_DIR=$target "$CARGO_BIN" build $lock \
            -p praxis-ai-proxy --no-default-features --features full,store-sqlite
    ) || die "[ai] server build failed"

    [ -x "$target/debug/praxis" ] || \
        die "[ai] expected CLI binary not found: $target/debug/praxis"
    [ -x "$target/debug/praxis-ai" ] || \
        die "[ai] expected server binary not found: $target/debug/praxis-ai"
    cp "$target/debug/praxis" "$BIN_DIR/praxis"
    cp "$target/debug/praxis-ai" "$BIN_DIR/praxis-ai"
    chmod 755 "$BIN_DIR/praxis" "$BIN_DIR/praxis-ai"
    log "[ai] artifacts: $BIN_DIR/praxis, $BIN_DIR/praxis-ai"
}

build_identity() {
    lock=$(cargo_lock_flag "$PRAXIS_SRC" praxis)
    target=${PRAXIS_CARGO_TARGET_DIR:-${CARGO_TARGET_DIR:-$CACHE_DIR/cargo-target/praxis}}

    log "[praxis] building/testing the authenticated-identity filter seam"
    (
        cd "$PRAXIS_SRC"
        CARGO_TARGET_DIR=$target "$CARGO_BIN" test $lock \
            -p praxis-proxy-filter --test authenticated_identity
    ) || die "[praxis] filter build/test failed"
}

build_shadow_adapter() {
    log "[maas] building shadow-adapter"
    (
        cd "$MAAS_SRC/maas-controller"
        "$GO_BIN" build -o "$BIN_DIR/shadow-adapter" ./cmd/shadow-adapter
    ) || die "[maas] shadow-adapter build failed"
    [ -x "$BIN_DIR/shadow-adapter" ] || \
        die "[maas] expected binary not found: $BIN_DIR/shadow-adapter"
    log "[maas] artifact: $BIN_DIR/shadow-adapter"
}

build_image() {
    [ "$WITH_IMAGE" -eq 1 ] || return 0
    log "[$ENGINE] building image $IMAGE (PRAXIS_AI_FEATURES=full,store-sqlite)"
    # PRAXIS_IMAGE_BUILD_ARGS is intentionally word-split so callers can pass
    # extra engine options without eval, for example:
    #   PRAXIS_IMAGE_BUILD_ARGS='--build-arg CARGO_PROFILE_RELEASE_LTO=false'
    # shellcheck disable=SC2086
    "$ENGINE" build \
        --build-arg PRAXIS_AI_FEATURES=full,store-sqlite \
        ${PRAXIS_IMAGE_BUILD_ARGS:-} \
        -t "$IMAGE" \
        -f "$AI_SRC/Containerfile" \
        "$AI_SRC" || die "container image build failed"
}

write_env_file() {
    tmp=$ENV_FILE.tmp.$$
    {
        printf '# Generated by build-all.sh; source this file to use the PoC artifacts.\n'
        printf '# ai:     %s @ %s (%s)\n' "$AI_REPO" "$AI_REF" \
            "$(git -C "$AI_SRC" rev-parse HEAD)"
        printf '# praxis: %s @ %s (%s)\n' "$PRAXIS_REPO" "$PRAXIS_REF" \
            "$(git -C "$PRAXIS_SRC" rev-parse HEAD)"
        printf '# maas:   %s @ %s (%s)\n' "$MAAS_REPO" "$MAAS_REF" \
            "$(git -C "$MAAS_SRC" rev-parse HEAD)"
        printf 'export PRAXIS_BIN=%s\n' "$(shell_quote "$BIN_DIR/praxis")"
        printf 'export PRAXIS_AI_BIN=%s\n' "$(shell_quote "$BIN_DIR/praxis-ai")"
        printf 'export SHADOW_ADAPTER_BIN=%s\n' \
            "$(shell_quote "$BIN_DIR/shadow-adapter")"
        if [ "$WITH_IMAGE" -eq 1 ]; then
            printf 'export PRAXIS_IMAGE=%s\n' "$(shell_quote "$IMAGE")"
        fi
    } >"$tmp"
    mv "$tmp" "$ENV_FILE"
    log "wrote $ENV_FILE"
}

print_summary() {
    printf '\n[build-all] Build complete.\n'
    printf '  praxis CLI:      %s\n' "$BIN_DIR/praxis"
    printf '  praxis-ai:       %s\n' "$BIN_DIR/praxis-ai"
    printf '  shadow-adapter:  %s\n' "$BIN_DIR/shadow-adapter"
    if [ "$WITH_IMAGE" -eq 1 ]; then
        printf '  container image: %s\n' "$IMAGE"
    fi
    printf '  environment:     %s\n' "$ENV_FILE"
    printf '\nrun-demo.sh and smoke-test.sh source that env file automatically.\n'
    printf 'To run the host demo now:\n'
    printf '  source %s && %s --runtime host\n' \
        "$(shell_quote "$ENV_FILE")" "$(shell_quote "$SCRIPT_DIR/run-demo.sh")"
    printf 'To run the host smoke test:\n'
    printf '  source %s && %s --mode host\n' \
        "$(shell_quote "$ENV_FILE")" "$(shell_quote "$SCRIPT_DIR/smoke-test.sh")"
    if [ "$WITH_IMAGE" -eq 1 ]; then
        printf 'To run the container demo:\n'
        printf '  source %s && CONTAINER_ENGINE=%s %s --runtime container\n' \
            "$(shell_quote "$ENV_FILE")" "$ENGINE" \
            "$(shell_quote "$SCRIPT_DIR/run-demo.sh")"
    fi
}

require_command git "git is required"
require_command "$CARGO_BIN" "cargo is required (set CARGO or install Rust)"
require_command "$GO_BIN" "Go is required (set GO or install Go)"
if [ "$WITH_IMAGE" -eq 1 ]; then
    resolve_engine
fi

log "build root: $BUILD_ROOT"
log "cache dir:  $CACHE_DIR"
sync_checkout ai "$AI_REPO" "$AI_REF" "$AI_SRC"
sync_checkout praxis "$PRAXIS_REPO" "$PRAXIS_REF" "$PRAXIS_SRC"
sync_checkout maas "$MAAS_REPO" "$MAAS_REF" "$MAAS_SRC"

build_ai
build_identity
build_shadow_adapter
build_image
write_env_file
print_summary