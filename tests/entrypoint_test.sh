#!/bin/sh
# =============================================================================
# entrypoint_test.sh — unit tests for scripts/entrypoint.sh
#
# Covers (per newfeatures.md §5): configuration validation, environment
# variable parsing / rclone config generation, rclone+mergerfs argument
# builders, and mount detection against a fixture /proc/mounts file.
#
# Environment is passed via `env` on the subshell invocation so it is visible
# both when the script is sourced (knobs are captured at source time) and when
# its functions are called afterwards.
#
# Run:  sh tests/entrypoint_test.sh
# =============================================================================
set -u

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
SCRIPT="$ROOT/scripts/entrypoint.sh"
FIXTURE="$ROOT/tests/fixtures/proc-mounts"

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

assert_not_contains() { # assert_not_contains <name> <haystack> <needle>
    case "$2" in
        *"$3"*) FAIL=$((FAIL + 1)); echo "FAIL - $1: found unwanted '$3'" ;;
        *) PASS=$((PASS + 1)); echo "ok - $1" ;;
    esac
}

# src_env <assignments-string> <snippet>
# Sources the entrypoint in a fresh shell with the given environment, then
# evaluates <snippet>. The assignments string is shell-quoted (values may
# contain spaces if quoted). ENTRYPOINT_TESTING=1 prevents main() from
# running at source time. Combined stdout+stderr is echoed; caller captures rc.
src_env() {
    (
        eval "export ENTRYPOINT_TESTING=1 $1"
        sh -c ". \"\$1\" && $2" _ "$SCRIPT" </dev/null 2>&1
    )
}

VALID="S4_MEDIA_BUCKET=media S4_ENDPOINT_URL=https://s4.example.com S4_ACCESS_KEY=AKIA S4_SECRET_KEY=secret"

echo "== entrypoint.sh unit tests =="

# --- Passthrough & sourcing guard ---------------------------------------------
out=$(sh "$SCRIPT" -- sh -c 'echo passthrough-ok' 2>&1); rc=$?
check "'--' passthrough executes the command" "$rc" 0
if [ "$out" = "passthrough-ok" ]; then
    PASS=$((PASS + 1)); echo "ok - passthrough output is correct"
else
    FAIL=$((FAIL + 1)); echo "FAIL - passthrough output (got: $out)"
fi

out=$(ENTRYPOINT_TESTING=1 sh -c ". \"\$1\"" _ "$SCRIPT" </dev/null 2>&1); rc=$?
check "sourcing with ENTRYPOINT_TESTING=1 does not run main" "$rc" 0

out=$(env -i PATH="$PATH" sh "$SCRIPT" </dev/null 2>&1); rc=$?
check "running without config fails fast" "$rc" 1
assert_contains "missing-config error names S4_MEDIA_BUCKET" "$out" "S4_MEDIA_BUCKET is required"

# --- validate_config ------------------------------------------------------------
out=$(src_env "$VALID" 'validate_config'); rc=$?
check "validate_config: complete valid config exits 0" "$rc" 0

out=$(src_env "S4_MEDIA_BUCKET= S4_ENDPOINT_URL=https://e S4_ACCESS_KEY=a S4_SECRET_KEY=s" 'validate_config'); rc=$?
check "validate_config: empty S4_MEDIA_BUCKET rejected" "$rc" 1
assert_contains "empty S4_MEDIA_BUCKET error message" "$out" "S4_MEDIA_BUCKET is required"

out=$(src_env "S4_MEDIA_BUCKET=b S4_ENDPOINT_URL= S4_ACCESS_KEY=a S4_SECRET_KEY=s" 'validate_config'); rc=$?
check "validate_config: empty S4_ENDPOINT_URL rejected" "$rc" 1
assert_contains "empty S4_ENDPOINT_URL error message" "$out" "S4_ENDPOINT_URL is required"

out=$(src_env "S4_MEDIA_BUCKET=b S4_ENDPOINT_URL=https://e S4_ACCESS_KEY= S4_SECRET_KEY=s" 'validate_config'); rc=$?
check "validate_config: empty S4_ACCESS_KEY rejected" "$rc" 1
assert_contains "empty S4_ACCESS_KEY error message" "$out" "S4_ACCESS_KEY is required"

out=$(src_env "S4_MEDIA_BUCKET=b S4_ENDPOINT_URL=https://e S4_ACCESS_KEY=a S4_SECRET_KEY=" 'validate_config'); rc=$?
check "validate_config: empty S4_SECRET_KEY rejected" "$rc" 1
assert_contains "empty S4_SECRET_KEY error message" "$out" "S4_SECRET_KEY is required"

# AWS-convention fallbacks (rclone convention; accepted for compatibility)
out=$(src_env "S4_MEDIA_BUCKET=b S4_ENDPOINT_URL=https://e AWS_ACCESS_KEY_ID=aws-ak AWS_SECRET_ACCESS_KEY=aws-sk" 'validate_config'); rc=$?
check "validate_config: AWS_* fallback credentials accepted" "$rc" 0

out=$(src_env "S4_MEDIA_BUCKET=b S4_ENDPOINT_URL=https://e S4_ACCESS_KEY= AWS_ACCESS_KEY_ID=aws-ak S4_SECRET_KEY= AWS_SECRET_ACCESS_KEY=aws-sk" 'validate_config'); rc=$?
check "validate_config: explicit-empty S4_* falls back to AWS_*" "$rc" 0

# S4_REMOTE_PATH rules
out=$(src_env "$VALID S4_REMOTE_PATH=/abs" 'validate_config'); rc=$?
check "validate_config: S4_REMOTE_PATH with leading slash rejected" "$rc" 1
assert_contains "leading-slash error message" "$out" "without leading/trailing slashes"

out=$(src_env "$VALID S4_REMOTE_PATH=trailing/" 'validate_config'); rc=$?
check "validate_config: S4_REMOTE_PATH with trailing slash rejected" "$rc" 1

out=$(src_env "$VALID S4_REMOTE_PATH=media/movies" 'validate_config'); rc=$?
check "validate_config: relative S4_REMOTE_PATH accepted" "$rc" 0

out=$(src_env "S4_MEDIA_BUCKET=b S4_ENDPOINT_URL=https://e S4_ACCESS_KEY=a S4_SECRET_KEY=s RCLONE_REMOTE_NAME=bad-name" 'validate_config'); rc=$?
check "validate_config: remote name with dash rejected" "$rc" 1

# --- configure_rclone_env ---------------------------------------------------------
cfg=$(src_env "$VALID RCLONE_REMOTE_NAME=s4" 'configure_rclone_env && printf "%s\n" \
    "${RCLONE_CONFIG_S4_TYPE:-}" "${RCLONE_CONFIG_S4_PROVIDER:-}" \
    "${RCLONE_CONFIG_S4_ENDPOINT:-}" "${RCLONE_CONFIG_S4_ACCESS_KEY_ID:-}" \
    "${RCLONE_CONFIG_S4_SECRET_ACCESS_KEY:-}" "${AWS_ACCESS_KEY_ID:-}" "${AWS_SECRET_ACCESS_KEY:-}"'); rc=$?
check "configure_rclone_env: exits cleanly" "$rc" 0
assert_contains "rclone type=s3"      "$cfg" "s3"
assert_contains "rclone provider set" "$cfg" "Other"
assert_contains "rclone endpoint"     "$cfg" "https://s4.example.com"
assert_contains "rclone access key"   "$cfg" "AKIA"
assert_contains "rclone secret key"   "$cfg" "secret"

cfg=$(src_env "S4_MEDIA_BUCKET=b S4_ENDPOINT_URL=https://e AWS_ACCESS_KEY_ID=aws-ak AWS_SECRET_ACCESS_KEY=aws-sk RCLONE_REMOTE_NAME=s4" 'configure_rclone_env && printf "%s\n" "${RCLONE_CONFIG_S4_ACCESS_KEY_ID:-}" "${RCLONE_CONFIG_S4_SECRET_ACCESS_KEY:-}"')
assert_contains "AWS fallback creds reach rclone config" "$cfg" "aws-ak"
assert_contains "AWS fallback secret reaches rclone config" "$cfg" "aws-sk"

cfg=$(src_env "$VALID RCLONE_REMOTE_NAME=my_remote" 'configure_rclone_env && printf "%s" "${RCLONE_CONFIG_MY_REMOTE_TYPE:-}"')
assert_contains "custom remote name uppercased with underscore" "$cfg" "s3"

# --- build_rclone_args --------------------------------------------------------------
args=$(src_env "$VALID" 'build_rclone_args')
first=$(printf '%s' "$args" | awk 'NR==1')
check "rclone args begin with 'mount'" "$([ "$first" = "mount" ] && echo 0 || echo 1)" 0
assert_contains "remote includes bucket"   "$args" "s4:media"
assert_contains "mount point present"      "$args" "/mnt/remote"
assert_contains "vfs-cache-mode=full"      "$args" "vfs-cache-mode=full"
assert_contains "vfs-cache-max-size=30G"   "$args" "vfs-cache-max-size=30G"
assert_contains "vfs-read-chunk-size=128M" "$args" "vfs-read-chunk-size=128M"
assert_contains "chunk-size-limit=1G"      "$args" "vfs-read-chunk-size-limit=1G"
assert_contains "rc server enabled"        "$args" "--rc"
assert_contains "metrics addr configured"  "$args" "rc-addr=127.0.0.1:5572"
assert_contains "no on-disk rclone config" "$args" "config=/dev/null"

args=$(src_env "$VALID S4_REMOTE_PATH=tv/shows" 'build_rclone_args')
assert_contains "S4_REMOTE_PATH appended to remote" "$args" "s4:media/tv/shows"

args=$(src_env "$VALID RCLONE_EXTRA_ARGS='--read-only --uid=1000'" 'build_rclone_args')
assert_contains "RCLONE_EXTRA_ARGS appended (1/2)" "$args" "--read-only"
assert_contains "RCLONE_EXTRA_ARGS appended (2/2)" "$args" "--uid=1000"

# --- build_mergerfs_args --------------------------------------------------------------
args=$(src_env "$VALID" 'build_mergerfs_args')
first=$(printf '%s' "$args" | awk 'NR==1')
check "mergerfs stays in foreground for supervision" "$([ "$first" = "-f" ] && echo 0 || echo 1)" 0
assert_contains "mergerfs branches local+remote" "$args" "/cache/local:/mnt/remote"
assert_contains "mergerfs mount point"           "$args" "/mnt/media"
assert_contains "mergerfs allow_other"           "$args" "allow_other"
assert_contains "mergerfs mfs create policy"     "$args" "category.create=mfs"
assert_contains "mergerfs moveonenospc"          "$args" "moveonenospc=true"

args=$(src_env "$VALID MERGERFS_EXTRA_ARGS='-o sync_read'" 'build_mergerfs_args')
assert_contains "MERGERFS_EXTRA_ARGS appended" "$args" "sync_read"

# --- mount detection --------------------------------------------------------------------
out=$(ENTRYPOINT_TESTING=1 MOUNTS_FILE="$FIXTURE" sh -c ". \"\$1\" && is_mounted /mnt/remote" _ "$SCRIPT" </dev/null 2>&1); rc=$?
check "is_mounted: fixture has /mnt/remote" "$rc" 0

out=$(ENTRYPOINT_TESTING=1 MOUNTS_FILE="$FIXTURE" sh -c ". \"\$1\" && is_mounted /mnt/missing" _ "$SCRIPT" </dev/null 2>&1); rc=$?
check "is_mounted: unknown path not mounted" "$rc" 1

out=$(ENTRYPOINT_TESTING=1 MOUNTS_FILE="$FIXTURE" MOUNT_TIMEOUT=1 sh -c ". \"\$1\" && wait_for_mount /mnt/remote" _ "$SCRIPT" </dev/null 2>&1); rc=$?
check "wait_for_mount: returns promptly when mounted" "$rc" 0

out=$(ENTRYPOINT_TESTING=1 MOUNTS_FILE="$FIXTURE" MOUNT_TIMEOUT=1 sh -c ". \"\$1\" && wait_for_mount /mnt/missing" _ "$SCRIPT" </dev/null 2>&1); rc=$?
check "wait_for_mount: times out when never mounted" "$rc" 1

out=$(ENTRYPOINT_TESTING=1 MOUNTS_FILE="$FIXTURE" sh -c ". \"\$1\" && cleanup_mount /mnt/missing" _ "$SCRIPT" </dev/null 2>&1); rc=$?
check "cleanup_mount: no-op for an unmounted path" "$rc" 0

out=$(ENTRYPOINT_TESTING=1 sh -c ". \"\$1\" && reap_children 1" _ "$SCRIPT" </dev/null 2>&1); rc=$?
check "reap_children: no-op with no live children" "$rc" 0

# --- Summary -----------------------------------------------------------------------------
echo
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
