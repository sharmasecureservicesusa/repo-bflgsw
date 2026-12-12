#!/bin/sh
# =============================================================================
# entrypoint.sh — storage sidecar supervisor for plexkubedev.
#
# Orchestrates, in order:
#   1. Validate configuration (from environment, injected by Kubernetes Secret)
#   2. Export rclone S3 backend config as RCLONE_CONFIG_<NAME>_* env vars
#   3. Start `rclone mount` of the S4 bucket with VFS full caching (background)
#   4. Wait for the remote mount to appear
#   5. Start `mergerfs` unifying the local write layer + remote mount (background)
#   6. Mark ready, then supervise both processes; clean shutdown on SIGTERM/SIGINT
#
# All tuning knobs are environment variables — see the Helm chart values.yaml.
# Set ENTRYPOINT_TESTING=1 to source this file from unit tests without running main.
# =============================================================================
set -u

# `--` passthrough: run an arbitrary command in this image instead of the
# supervisor (used by CI smoke tests and `kubectl exec ... -- rclone version`).
if [ "${1:-}" = "--" ]; then
    shift
    exec "$@"
fi

# --- Configurable knobs (Helm chart renders these via `env`) -----------------
RCLONE_REMOTE_NAME="${RCLONE_REMOTE_NAME:-s4}"
S4_MEDIA_BUCKET="${S4_MEDIA_BUCKET:-${S4_BUCKET:-}}"
S4_ENDPOINT_URL="${S4_ENDPOINT_URL:-${S4_ENDPOINT:-}}"
S4_REMOTE_PATH="${S4_REMOTE_PATH:-}"
# Credentials: S4_ACCESS_KEY / S4_SECRET_KEY are canonical (matching the
# Kubernetes Secret keys and the GitHub Actions secrets S4_ACCESS_KEY /
# S4_SECRET_KEY). The rclone-convention AWS_ACCESS_KEY_ID /
# AWS_SECRET_ACCESS_KEY are accepted as fallbacks.
S4_ACCESS_KEY="${S4_ACCESS_KEY:-${AWS_ACCESS_KEY_ID:-}}"
S4_SECRET_KEY="${S4_SECRET_KEY:-${AWS_SECRET_ACCESS_KEY:-}}"

RCLONE_MOUNT_POINT="${RCLONE_MOUNT_POINT:-/mnt/remote}"
MERGERFS_MOUNT_POINT="${MERGERFS_MOUNT_POINT:-/mnt/media}"
LOCAL_LAYER_DIR="${LOCAL_LAYER_DIR:-/cache/local}"
VFS_CACHE_DIR="${VFS_CACHE_DIR:-/cache/vfs}"
RC_ADDR="${RC_ADDR:-127.0.0.1:5572}"
MOUNTS_FILE="${MOUNTS_FILE:-/proc/mounts}"

VFS_CACHE_MODE="${VFS_CACHE_MODE:-full}"
VFS_CACHE_MAX_SIZE="${VFS_CACHE_MAX_SIZE:-30G}"
VFS_READ_CHUNK_SIZE="${VFS_READ_CHUNK_SIZE:-128M}"
VFS_READ_CHUNK_SIZE_LIMIT="${VFS_READ_CHUNK_SIZE_LIMIT:-1G}"
VFS_DIR_CACHE_TIME="${VFS_DIR_CACHE_TIME:-1h}"
VFS_BUFFER_SIZE="${VFS_BUFFER_SIZE:-64M}"
VFS_READ_AHEAD="${VFS_READ_AHEAD:-512M}"

MERGERFS_EXTRA_ARGS="${MERGERFS_EXTRA_ARGS:-}"
RCLONE_EXTRA_ARGS="${RCLONE_EXTRA_ARGS:-}"
MOUNT_TIMEOUT="${MOUNT_TIMEOUT:-120}"
# Consecutive failed in-place rebuilds (rclone/mergerfs crash recovery)
# tolerated before the supervisor gives up and fails the container.
MAX_RECOVER_ATTEMPTS="${MAX_RECOVER_ATTEMPTS:-3}"
# In-place rebuilds cap the MergerFS wait short: mounting is a local
# operation, so a mergerfs that has not appeared within seconds is hung and
# should fail fast to keep a rebuild cycle inside the liveness budget.
# rclone keeps the full MOUNT_TIMEOUT (network-bound).
REBUILD_MERGERFS_TIMEOUT="${REBUILD_MERGERFS_TIMEOUT:-15}"
READY_FILE="${READY_FILE:-/tmp/storage-ready}"

# --- Teldrive (Telegram cloud drive) mount — optional -----------------------
# When TELDRIVE_ENABLED=true a second rclone (the tgdrive fork, which has the
# native `teldrive` backend) mounts the teldrive files and the MergerFS
# branches grow to local:s4:teldrive so both mounts feed the Plex media layer.
TELDRIVE_ENABLED="${TELDRIVE_ENABLED:-false}"
TELDRIVE_MOUNT_DIR="${TELDRIVE_MOUNT_DIR:-/mnt/teldrive}"
TELEDRIVE_API_HOST="${TELEDRIVE_API_HOST:-http://127.0.0.1:8080}"
TELEDRIVE_API_KEY="${TELEDRIVE_API_KEY:-}"
RC_TELDRIVE_ADDR="${RC_TELDRIVE_ADDR:-127.0.0.1:5573}"
TELDRIVE_VFS_CACHE_DIR="${TELDRIVE_VFS_CACHE_DIR:-/cache/vfs-teldrive}"
TELDRIVE_VFS_CACHE_MODE="${TELDRIVE_VFS_CACHE_MODE:-full}"
TELDRIVE_VFS_CACHE_MAX_SIZE="${TELDRIVE_VFS_CACHE_MAX_SIZE:-10G}"
RCLONE_TELDRIVE_BIN="${RCLONE_TELDRIVE_BIN:-/usr/local/bin/rclone-teldrive}"
## Seconds between background retries of the teldrive mount while it is
## unavailable (degraded mode).
TELDRIVE_RETRY_INTERVAL="${TELDRIVE_RETRY_INTERVAL:-60}"

RCLONE_PID=""
TELDRIVE_PID=""
MERGERFS_PID=""
SHUTDOWN=0
## 1 once the teldrive mount is up (drives the MergerFS branch set).
TELDRIVE_MOUNT_READY=0

log() { echo "[storage-sidecar] $(date -u '+%Y-%m-%dT%H:%M:%SZ') $*"; }
die() { log "FATAL: $*"; exit 1; }

# --- Validation --------------------------------------------------------------
validate_config() {
    [ -n "$S4_MEDIA_BUCKET" ] || die "S4_MEDIA_BUCKET is required"
    [ -n "$S4_ENDPOINT_URL" ] || die "S4_ENDPOINT_URL is required (e.g. https://s3.us-east-1.s4.mega.io)"
    [ -n "$S4_ACCESS_KEY" ] || die "S4_ACCESS_KEY is required (or AWS_ACCESS_KEY_ID)"
    [ -n "$S4_SECRET_KEY" ] || die "S4_SECRET_KEY is required (or AWS_SECRET_ACCESS_KEY)"
    case "$S4_REMOTE_PATH" in
        /*|*/) die "S4_REMOTE_PATH must be relative, without leading/trailing slashes: '$S4_REMOTE_PATH'" ;;
    esac
    case "$RCLONE_REMOTE_NAME" in
        *[!a-zA-Z0-9_]*) die "RCLONE_REMOTE_NAME may only contain [a-zA-Z0-9_]: '$RCLONE_REMOTE_NAME'" ;;
    esac
    return 0
}

# --- rclone backend config via environment (no config files on disk) ---------
configure_rclone_env() {
    _UPPER=$(printf '%s' "$RCLONE_REMOTE_NAME" | tr '[:lower:]-' '[:upper:]_')
    export "RCLONE_CONFIG_${_UPPER}_TYPE=s3"
    export "RCLONE_CONFIG_${_UPPER}_PROVIDER=Other"
    export "RCLONE_CONFIG_${_UPPER}_ENDPOINT=$S4_ENDPOINT_URL"
    export "RCLONE_CONFIG_${_UPPER}_ACCESS_KEY_ID=$S4_ACCESS_KEY"
    export "RCLONE_CONFIG_${_UPPER}_SECRET_ACCESS_KEY=$S4_SECRET_KEY"
    # AWS-convention fallbacks so plain `rclone lsd s4:` / debugging tools work too.
    export AWS_ACCESS_KEY_ID="$S4_ACCESS_KEY"
    export AWS_SECRET_ACCESS_KEY="$S4_SECRET_KEY"
}

# --- Argument builders (one arg per line; unit-tested) ------------------------
build_rclone_args() {
    printf '%s\n' \
        "mount" \
        "${RCLONE_REMOTE_NAME}:${S4_MEDIA_BUCKET}${S4_REMOTE_PATH:+/${S4_REMOTE_PATH}}" \
        "$RCLONE_MOUNT_POINT" \
        "--config=/dev/null" \
        "--rc" "--rc-addr=$RC_ADDR" "--rc-no-auth" "--rc-enable-metrics" \
        "--vfs-cache-mode=$VFS_CACHE_MODE" \
        "--cache-dir=$VFS_CACHE_DIR" \
        "--vfs-cache-max-size=$VFS_CACHE_MAX_SIZE" \
        "--vfs-read-chunk-size=$VFS_READ_CHUNK_SIZE" \
        "--vfs-read-chunk-size-limit=$VFS_READ_CHUNK_SIZE_LIMIT" \
        "--dir-cache-time=$VFS_DIR_CACHE_TIME" \
        "--poll-interval=0" \
        "--buffer-size=$VFS_BUFFER_SIZE" \
        "--vfs-read-ahead=$VFS_READ_AHEAD" \
        "--allow-other" \
        "--log-level=INFO"
    if [ -n "$RCLONE_EXTRA_ARGS" ]; then
        # shellcheck disable=SC2086
        printf '%s\n' $RCLONE_EXTRA_ARGS
    fi
    return 0
}

build_mergerfs_args() {
    _branches="${LOCAL_LAYER_DIR}:${RCLONE_MOUNT_POINT}"
    # The teldrive branch is only added once its mount is actually up
    # (TELDRIVE_MOUNT_READY) — see the degraded-mode logic in main().
    if [ "$TELDRIVE_ENABLED" = "true" ] && [ "$TELDRIVE_MOUNT_READY" -eq 1 ]; then
        _branches="${_branches}:${TELDRIVE_MOUNT_DIR}"
    fi
    # Keep the supervised PID alive; daemonizing would look like a crash.
    printf '%s\n' \
        "-f" \
        "$_branches" \
        "$MERGERFS_MOUNT_POINT" \
        "-o" \
        "allow_other,use_ino,fsname=mergerfs-plex,category.create=mfs,minfreespace=10G,moveonenospc=true,dropcacheonclose=true"
    if [ -n "$MERGERFS_EXTRA_ARGS" ]; then
        # shellcheck disable=SC2086
        printf '%s\n' $MERGERFS_EXTRA_ARGS
    fi
    return 0
}

build_teldrive_args() {
    printf '%s\n' \
        "mount" \
        "teldrive:" \
        "$TELDRIVE_MOUNT_DIR" \
        "--config=/dev/null" \
        "--rc" "--rc-addr=$RC_TELDRIVE_ADDR" "--rc-no-auth" \
        "--vfs-cache-mode=$TELDRIVE_VFS_CACHE_MODE" \
        "--cache-dir=$TELDRIVE_VFS_CACHE_DIR" \
        "--vfs-cache-max-size=$TELDRIVE_VFS_CACHE_MAX_SIZE" \
        "--allow-other" \
        "--log-level=INFO"
    return 0
}

configure_teldrive_env() {
    export RCLONE_CONFIG_TELDRIVE_TYPE=teldrive
    export RCLONE_CONFIG_TELDRIVE_API_HOST="$TELEDRIVE_API_HOST"
    if [ -n "$TELEDRIVE_API_KEY" ]; then
        export RCLONE_CONFIG_TELDRIVE_API_KEY="$TELEDRIVE_API_KEY"
    fi
}

teldrive_alive() {
    if [ "$TELDRIVE_ENABLED" = "true" ] && [ -n "$TELDRIVE_PID" ]; then
        kill -0 "$TELDRIVE_PID" 2>/dev/null
    else
        return 0
    fi
}

# Best-effort attempt to bring up the teldrive rclone mount. Returns 0 once
# the mount is visible (TELDRIVE_PID left running); on failure the child is
# reaped and TELDRIVE_PID cleared so the caller can continue in degraded
# mode (S4-only media layer) and retry later.
try_mount_teldrive() {
    configure_teldrive_env
    mkdir -p "$TELDRIVE_MOUNT_DIR" "$TELDRIVE_VFS_CACHE_DIR"
    log "Starting teldrive rclone mount (${TELEDRIVE_API_HOST}) at ${TELDRIVE_MOUNT_DIR}..."
    # shellcheck disable=SC2046
    "$RCLONE_TELDRIVE_BIN" $(build_teldrive_args) &
    TELDRIVE_PID=$!
    if wait_for_mount "$TELDRIVE_MOUNT_DIR"; then
        log "teldrive mount is ready."
        return 0
    fi
    log "teldrive mount did not appear at ${TELDRIVE_MOUNT_DIR} within ${MOUNT_TIMEOUT}s."
    kill -TERM "$TELDRIVE_PID" 2>/dev/null
    wait "$TELDRIVE_PID" 2>/dev/null || true
    TELDRIVE_PID=""
    return 1
}

start_mergerfs() {
    _mt="${1:-$MOUNT_TIMEOUT}"
    _branch_note="${LOCAL_LAYER_DIR}:${RCLONE_MOUNT_POINT}"
    if [ "$TELDRIVE_MOUNT_READY" -eq 1 ]; then
        _branch_note="${_branch_note}:${TELDRIVE_MOUNT_DIR}"
    fi
    log "Starting MergerFS unified layer (${_branch_note} -> ${MERGERFS_MOUNT_POINT})..."
    # shellcheck disable=SC2046
    mergerfs $(build_mergerfs_args) &
    MERGERFS_PID=$!
    if ! wait_for_mount "$MERGERFS_MOUNT_POINT" "$_mt"; then
        log "mergerfs mount did not appear at ${MERGERFS_MOUNT_POINT} within ${_mt}s."
        return 1
    fi
    return 0
}

# Swap MergerFS to the branch set implied by TELDRIVE_MOUNT_READY (upgrade to
# include the teldrive branch, or demote back to S4-only when teldrive dies).
# The media mount point itself is unchanged; Plex IO stalls briefly.
remount_mergerfs() {
    kill -TERM "$MERGERFS_PID" 2>/dev/null
    wait "$MERGERFS_PID" 2>/dev/null || true
    MERGERFS_PID=""
    cleanup_mount "$MERGERFS_MOUNT_POINT" || true
    sleep 1
    start_mergerfs
}

# --- Mount helpers ------------------------------------------------------------
is_mounted() {
    awk -v m="$1" '$2==m {f=1} END {exit f ? 0 : 1}' "$MOUNTS_FILE"
}

# Unmount a FUSE mount point if it is currently mounted. Best effort and
# idempotent — called on every exit/rebuild path so no stale FUSE mount is
# ever left behind: with Bidirectional mount propagation a stale mount
# reaches the host's emptyDir and wedges every future container start with
# "transport endpoint is not connected".
cleanup_mount() {
    _mp="$1"
    if ! is_mounted "$_mp"; then
        return 0
    fi
    log "Unmounting ${_mp}..."
    if fusermount3 -u "$_mp" 2>/dev/null; then
        return 0
    fi
    if fusermount -u "$_mp" 2>/dev/null; then
        return 0
    fi
    if umount "$_mp" 2>/dev/null; then
        return 0
    fi
    log "Regular unmount of ${_mp} failed; falling back to a lazy unmount."
    if fusermount3 -uz "$_mp" 2>/dev/null \
        || fusermount -uz "$_mp" 2>/dev/null \
        || umount -l "$_mp" 2>/dev/null; then
        return 0
    fi
    log "WARNING: could not unmount ${_mp}; a stale mount may wedge future container starts."
    return 1
}

wait_for_mount() {
    _path="$1"
    _timeout="${2:-$MOUNT_TIMEOUT}"
    _elapsed=0
    while [ "$_elapsed" -lt "$_timeout" ]; do
        if is_mounted "$_path"; then
            return 0
        fi
        _elapsed=$((_elapsed + 1))
        sleep 1
    done
    return 1
}

# Reap the background children with a bounded grace period: TERM survivors,
# poll briefly, KILL whatever is still alive, then reap. No FUSE daemon may
# outlive the unmounts that follow it. Clears the PID variables; safe to
# call repeatedly.
reap_children() {
    _grace="${1:-10}"
    for _pid in "$MERGERFS_PID" "$RCLONE_PID" "$TELDRIVE_PID"; do
        [ -n "$_pid" ] && kill -0 "$_pid" 2>/dev/null && kill -TERM "$_pid" 2>/dev/null
    done
    _waited=0
    while [ "$_waited" -lt "$_grace" ]; do
        _alive=0
        for _pid in "$MERGERFS_PID" "$RCLONE_PID" "$TELDRIVE_PID"; do
            [ -n "$_pid" ] && kill -0 "$_pid" 2>/dev/null && _alive=1
        done
        [ "$_alive" -eq 0 ] && break
        sleep 1
        _waited=$((_waited + 1))
    done
    for _pid in "$MERGERFS_PID" "$RCLONE_PID" "$TELDRIVE_PID"; do
        [ -n "$_pid" ] && kill -0 "$_pid" 2>/dev/null && kill -KILL "$_pid" 2>/dev/null
    done
    wait 2>/dev/null || true
    MERGERFS_PID=""
    RCLONE_PID=""
    TELDRIVE_PID=""
}

# --- Lifecycle ----------------------------------------------------------------
cleanup() {
    log "Shutting down storage stack..."
    reap_children 10
    rm -f "$READY_FILE"
    # Every exit path must leave no FUSE mount behind (see cleanup_mount).
    cleanup_mount "$MERGERFS_MOUNT_POINT" || true
    cleanup_mount "$RCLONE_MOUNT_POINT" || true
    cleanup_mount "$TELDRIVE_MOUNT_DIR" || true
    log "Storage stack stopped."
}

# Tear down and rebuild the whole stack in place. Called when the supervisor
# detects that rclone or mergerfs died: exiting the container would leave
# stale FUSE mounts (see cleanup_mount) that wedge the pod, so we recover
# instead. The critical S4+MergerFS media path is restored first; a teldrive
# branch that was up before the failure is retried afterwards by the
# supervise loop's degraded-retry path to keep media-layer downtime short.
rebuild_stack() {
    log "Rebuilding storage stack..."
    _teldrive_was_ready="$TELDRIVE_MOUNT_READY"
    reap_children 10
    TELDRIVE_MOUNT_READY=0
    cleanup_mount "$MERGERFS_MOUNT_POINT" || true
    cleanup_mount "$RCLONE_MOUNT_POINT" || true
    cleanup_mount "$TELDRIVE_MOUNT_DIR" || true
    rm -f "$READY_FILE"

    # shellcheck disable=SC2046
    rclone $(build_rclone_args) &
    RCLONE_PID=$!
    if ! wait_for_mount "$RCLONE_MOUNT_POINT"; then
        log "rebuild: rclone mount did not appear at ${RCLONE_MOUNT_POINT} within ${MOUNT_TIMEOUT}s."
        return 1
    fi

    if ! start_mergerfs "$REBUILD_MERGERFS_TIMEOUT"; then
        log "rebuild: mergerfs did not come up."
        return 1
    fi

    : > "$READY_FILE"
    log "Storage stack rebuilt and READY."
    if [ "$_teldrive_was_ready" -eq 1 ]; then
        # Ask the supervise loop to retry the teldrive mount immediately.
        _retry_countdown=0
    fi
    return 0
}

# Handle a detected stack failure: attempt one in-place rebuild. Returns 0
# when the stack is healthy again (or attempts remain), 1 when the supervisor
# should give up: the caller then breaks out and runs cleanup() — leaving
# every mount point unmounted — and exits non-zero so the Kubernetes restart
# starts from a clean slate instead of a stale host-propagated FUSE mount.
handle_stack_failure() {
    _reason="$1"
    log "${_reason} — attempting in-place rebuild."
    if rebuild_stack; then
        _recover_failures=0
        return 0
    fi
    _recover_failures=$((_recover_failures + 1))
    log "Stack rebuild failed (attempt ${_recover_failures}/${MAX_RECOVER_ATTEMPTS})."
    [ "$_recover_failures" -ge "$MAX_RECOVER_ATTEMPTS" ] && return 1
    return 0
}

on_signal() {
    SHUTDOWN=1
}

main() {
    validate_config
    configure_rclone_env

    mkdir -p "$LOCAL_LAYER_DIR" "$VFS_CACHE_DIR" "$RCLONE_MOUNT_POINT" "$MERGERFS_MOUNT_POINT"
    rm -f "$READY_FILE"

    # A previous container incarnation (e.g. SIGKILLed) can leave stale FUSE
    # mounts on the emptyDir; detach them so the fresh daemons below do not
    # stack on top of dead mount entries.
    cleanup_mount "$MERGERFS_MOUNT_POINT" || true
    cleanup_mount "$RCLONE_MOUNT_POINT" || true
    cleanup_mount "$TELDRIVE_MOUNT_DIR" || true

    log "Starting rclone VFS mount of ${RCLONE_REMOTE_NAME}:${S4_MEDIA_BUCKET}${S4_REMOTE_PATH:+/${S4_REMOTE_PATH}} at ${RCLONE_MOUNT_POINT} (cache: ${VFS_CACHE_DIR}, mode: ${VFS_CACHE_MODE})..."
    # shellcheck disable=SC2046
    rclone $(build_rclone_args) &
    RCLONE_PID=$!

    if ! wait_for_mount "$RCLONE_MOUNT_POINT"; then
        log "rclone mount did not appear at ${RCLONE_MOUNT_POINT} within ${MOUNT_TIMEOUT}s — failing startup; rclone output is in the container log."
        cleanup
        exit 1
    fi
    log "rclone mount is ready."

    if [ "$TELDRIVE_ENABLED" = "true" ]; then
        [ -n "$TELEDRIVE_API_HOST" ] || die "TELEDRIVE_API_HOST is required when TELDRIVE_ENABLED=true"
        if try_mount_teldrive; then
            TELDRIVE_MOUNT_READY=1
        else
            log "Continuing in degraded mode (S4-only media layer); retrying teldrive every ${TELDRIVE_RETRY_INTERVAL}s."
        fi
    fi

    if ! start_mergerfs; then
        cleanup
        exit 1
    fi

    : > "$READY_FILE"
    log "Storage stack is READY. Writes -> ${LOCAL_LAYER_DIR}; reads fall through to remote. Metrics: http://${RC_ADDR}/metrics"

    trap on_signal TERM INT

    # Supervise the stack. S4 rclone + MergerFS are critical (pod restarts on
    # their death); the teldrive mount is best-effort: retried while teldrive
    # is unavailable and demoted (without failing the pod) when it drops.
    _recover_failures=0
    _retry_countdown=$((TELDRIVE_RETRY_INTERVAL / 5))
    while [ "$SHUTDOWN" -eq 0 ]; do
        # Sleep in an interruptible child so signals are not lost.
        sleep 5 &
        wait $! || true
        [ "$SHUTDOWN" -eq 0 ] || break

        if ! kill -0 "$RCLONE_PID" 2>/dev/null; then
            handle_stack_failure "rclone (pid ${RCLONE_PID}) exited unexpectedly" || break
        elif ! kill -0 "$MERGERFS_PID" 2>/dev/null; then
            handle_stack_failure "mergerfs (pid ${MERGERFS_PID}) exited unexpectedly" || break
        elif [ "$TELDRIVE_ENABLED" != "true" ]; then
            continue
        elif [ "$TELDRIVE_MOUNT_READY" -eq 1 ]; then
            if ! kill -0 "$TELDRIVE_PID" 2>/dev/null; then
                log "teldrive rclone (pid ${TELDRIVE_PID}) exited — degrading to the S4-only media layer."
                wait "$TELDRIVE_PID" 2>/dev/null || true
                TELDRIVE_PID=""
                TELDRIVE_MOUNT_READY=0
                _retry_countdown=1
                remount_mergerfs || handle_stack_failure "MergerFS remount after teldrive loss failed" || break
            fi
        elif [ "$_retry_countdown" -le 0 ]; then
            if try_mount_teldrive; then
                TELDRIVE_MOUNT_READY=1
                _retry_countdown=$((TELDRIVE_RETRY_INTERVAL / 5))
                remount_mergerfs || handle_stack_failure "MergerFS remount after teldrive upgrade failed" || break
            else
                _retry_countdown=$((TELDRIVE_RETRY_INTERVAL / 5))
            fi
        else
            _retry_countdown=$((_retry_countdown - 1))
        fi
    done

    if [ "$SHUTDOWN" -eq 1 ]; then
        cleanup
        exit 0
    fi

    # Recovery budget exhausted: fail the container so Kubernetes restarts it.
    # cleanup() has already torn everything down (children reaped, mounts
    # detached), so the restart starts from a clean slate instead of a stale
    # host-propagated FUSE mount.
    cleanup
    exit 1
}

if [ "${ENTRYPOINT_TESTING:-0}" != "1" ]; then
    main "$@"
fi
