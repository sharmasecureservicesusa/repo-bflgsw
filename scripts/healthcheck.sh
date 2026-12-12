#!/bin/sh
# =============================================================================
# healthcheck.sh — container health check for the plexkubedev storage sidecar.
#
# Verifies, in order:
#   1. the rclone remote mount exists (per /proc/mounts)
#   2. the mergerfs unified mount exists
#   3. the rclone metrics endpoint answers
#   4. the merged layer is actually listable
#
# Env overrides (kept in sync with entrypoint.sh; useful for testing):
#   RCLONE_MOUNT_POINT, MERGERFS_MOUNT_POINT, RC_ADDR, MOUNTS_FILE
# =============================================================================
set -u

RCLONE_MOUNT_POINT="${RCLONE_MOUNT_POINT:-/mnt/remote}"
MERGERFS_MOUNT_POINT="${MERGERFS_MOUNT_POINT:-/mnt/media}"
RC_ADDR="${RC_ADDR:-127.0.0.1:5572}"
MOUNTS_FILE="${MOUNTS_FILE:-/proc/mounts}"

fail() { echo "healthcheck: FAILED — $*"; exit 1; }

is_mounted() {
    awk -v m="$1" '$2==m {f=1} END {exit f ? 0 : 1}' "$MOUNTS_FILE"
}

is_mounted "$RCLONE_MOUNT_POINT" || fail "rclone remote not mounted at ${RCLONE_MOUNT_POINT}"
is_mounted "$MERGERFS_MOUNT_POINT" || fail "mergerfs not mounted at ${MERGERFS_MOUNT_POINT}"

wget -qO- "http://${RC_ADDR}/metrics" >/dev/null 2>&1 \
    || fail "rclone metrics endpoint unreachable at ${RC_ADDR}"

ls "$MERGERFS_MOUNT_POINT" >/dev/null 2>&1 \
    || fail "merged layer at ${MERGERFS_MOUNT_POINT} is not listable"

echo "healthcheck: ok"
