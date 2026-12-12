#!/bin/sh
# =============================================================================
# healthcheck_test.sh — unit tests for scripts/healthcheck.sh
#
# Verifies failure paths for each mount check and (when wget + python are
# available) the full healthy path against a throwaway HTTP metrics stub.
#
# Run:  sh tests/healthcheck_test.sh
# =============================================================================
set -u

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
SCRIPT="$ROOT/scripts/healthcheck.sh"

PASS=0
FAIL=0

check() { # check <name> <actual_rc> <expected_rc>
    if [ "$2" -eq "$3" ]; then
        PASS=$((PASS + 1)); echo "ok - $1"
    else
        FAIL=$((FAIL + 1)); echo "FAIL - $1 (rc=$2, want $3)"
    fi
}

assert_contains() { # assert_contains <name> <haystack> <needle>
    case "$2" in
        *"$3"*) PASS=$((PASS + 1)); echo "ok - $1" ;;
        *) FAIL=$((FAIL + 1)); echo "FAIL - $1: missing '$3' in: $2" ;;
    esac
}

TMP=$(mktemp -d) || exit 1
trap 'rm -rf "$TMP"' EXIT INT TERM

echo "== healthcheck.sh unit tests =="

# --- Case 1: rclone mount missing ------------------------------------------------
: > "$TMP/empty"
out=$(RCLONE_MOUNT_POINT=/mnt/remote MERGERFS_MOUNT_POINT=/mnt/media \
    MOUNTS_FILE="$TMP/empty" sh "$SCRIPT" </dev/null 2>&1); rc=$?
check "missing rclone mount fails" "$rc" 1
assert_contains "error names the rclone mount" "$out" "rclone remote not mounted"

# --- Case 2: mergerfs mount missing ------------------------------------------------
printf 's4:media /mnt/remote fuse.rclone rw 0 0\n' > "$TMP/only-rclone"
out=$(RCLONE_MOUNT_POINT=/mnt/remote MERGERFS_MOUNT_POINT=/mnt/media \
    MOUNTS_FILE="$TMP/only-rclone" sh "$SCRIPT" </dev/null 2>&1); rc=$?
check "missing mergerfs mount fails" "$rc" 1
assert_contains "error names the mergerfs mount" "$out" "mergerfs not mounted"

# --- Case 3: full healthy path (needs wget + python for the metrics stub) ----------
PY=""
for _cand in python3 python; do
    if command -v "$_cand" >/dev/null 2>&1 && "$_cand" -c "import sys" >/dev/null 2>&1; then
        PY="$_cand"
        break
    fi
done
# Windows Store "python3" stubs pass `command -v` but are not real interpreters;
# the `-c "import sys"` probe above filters them out.
if command -v wget >/dev/null 2>&1 && [ -n "$PY" ]; then
    mkdir -p "$TMP/mnt/remote" "$TMP/mnt/media"
    {
        printf 's4:media %s fuse.rclone rw 0 0\n' "$TMP/mnt/remote"
        printf 'local:remote %s fuse.mergerfs rw 0 0\n' "$TMP/mnt/media"
    } > "$TMP/both"

    PORT=5599
    # http.server only serves files from its cwd — provide a dummy /metrics
    # file so wget gets a 200 (the real rclone RC endpoint always answers there).
    : > "$TMP/metrics"
    (cd "$TMP" && exec "$PY" -m http.server "$PORT" --bind 127.0.0.1) >/dev/null 2>&1 &
    SRV=$!
    _i=0
    while [ "$_i" -lt 20 ]; do
        if wget -qO/dev/null "http://127.0.0.1:$PORT/" 2>/dev/null; then
            break
        fi
        sleep 0.5
        _i=$((_i + 1))
    done

    out=$(RC_ADDR="127.0.0.1:$PORT" \
        RCLONE_MOUNT_POINT="$TMP/mnt/remote" MERGERFS_MOUNT_POINT="$TMP/mnt/media" \
        MOUNTS_FILE="$TMP/both" sh "$SCRIPT" </dev/null 2>&1); rc=$?
    check "healthy stack passes all checks" "$rc" 0
    assert_contains "success message printed" "$out" "healthcheck: ok"

    kill "$SRV" 2>/dev/null
    wait "$SRV" 2>/dev/null
else
    echo "skip - healthy-stack case requires wget and python (not found locally; covered in CI)"
fi

# --- Summary ---------------------------------------------------------------------------
echo
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
