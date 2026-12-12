# tmp-apply.py — apply handoff edits 1-7 with exact-match assertions.
# Reads each file preserving CRLF, converts old/new \n blocks to \r\n for
# matching, asserts each old block occurs exactly once, writes back CRLF.
import io, sys

def load(p):
    with io.open(p, 'r', encoding='utf-8', newline='') as f:
        return f.read()

def save(p, s):
    with io.open(p, 'w', encoding='utf-8', newline='') as f:
        f.write(s)

def crlf(s):
    return s.replace('\r\n', '\n').replace('\n', '\r\n')

APPLIED = []
FAILED = []

def apply(path, edits):
    s = load(path)
    for name, old, new in edits:
        o, n = crlf(old), crlf(new)
        cnt = s.count(o)
        if cnt != 1:
            FAILED.append('%s :: %s (count=%d)' % (path, name, cnt))
            continue
        s = s.replace(o, n)
        APPLIED.append('%s :: %s' % (path, name))
    save(path, s)

# ---------------------------------------------------------------- entrypoint.sh
ENTRY = 'scripts/entrypoint.sh'
E = []

E.append(('R0 handle_stack_failure comment', """# Handle a detected stack failure: attempt one in-place rebuild. Returns 0
# when the stack is healthy again (or attempts remain), 1 when the supervisor
# should give up and fail the container. cleanup() has left every mount
# point unmounted by then, so the Kubernetes restart starts from a clean
# slate instead of a stale host-propagated FUSE mount.
""", """# Handle a detected stack failure: attempt one in-place rebuild. Returns 0
# when the stack is healthy again (or attempts remain), 1 when the supervisor
# should give up: the caller then breaks out and runs cleanup() — leaving
# every mount point unmounted — and exits non-zero so the Kubernetes restart
# starts from a clean slate instead of a stale host-propagated FUSE mount.
"""))

E.append(('R1 main() stale-mount cleanup', """    mkdir -p "$LOCAL_LAYER_DIR" "$VFS_CACHE_DIR" "$RCLONE_MOUNT_POINT" "$MERGERFS_MOUNT_POINT"
    rm -f "$READY_FILE"
""", """    mkdir -p "$LOCAL_LAYER_DIR" "$VFS_CACHE_DIR" "$RCLONE_MOUNT_POINT" "$MERGERFS_MOUNT_POINT"
    rm -f "$READY_FILE"

    # A previous container incarnation (e.g. SIGKILLed) can leave stale FUSE
    # mounts on the emptyDir; detach them so the fresh daemons below do not
    # stack on top of dead mount entries.
    cleanup_mount "$MERGERFS_MOUNT_POINT" || true
    cleanup_mount "$RCLONE_MOUNT_POINT" || true
    cleanup_mount "$TELDRIVE_MOUNT_DIR" || true
"""))

E.append(('R2 rclone startup failure path', """    if ! wait_for_mount "$RCLONE_MOUNT_POINT"; then
        log "rclone mount did not appear at ${RCLONE_MOUNT_POINT} within ${MOUNT_TIMEOUT}s — dumping rclone output and exiting."
        kill -TERM "$RCLONE_PID" 2>/dev/null
        wait 2>/dev/null || true
        exit 1
    fi
""", """    if ! wait_for_mount "$RCLONE_MOUNT_POINT"; then
        log "rclone mount did not appear at ${RCLONE_MOUNT_POINT} within ${MOUNT_TIMEOUT}s — failing startup; rclone output is in the container log."
        cleanup
        exit 1
    fi
"""))

E.append(('R3 mergerfs startup failure path', """    if ! start_mergerfs; then
        kill -TERM "$RCLONE_PID" 2>/dev/null
        wait 2>/dev/null || true
        exit 1
    fi
""", """    if ! start_mergerfs; then
        cleanup
        exit 1
    fi
"""))

E.append(('R4 supervise loop rewrite', """    _retry_countdown=$((TELDRIVE_RETRY_INTERVAL / 5))
    while [ "$SHUTDOWN" -eq 0 ]; do
        # Sleep in an interruptible child so signals are not lost.
        sleep 5 &
        wait $! || true
        [ "$SHUTDOWN" -eq 0 ] || break

        if ! kill -0 "$RCLONE_PID" 2>/dev/null; then
            log "rclone (pid ${RCLONE_PID}) exited unexpectedly — failing pod."
            break
        fi
        if ! kill -0 "$MERGERFS_PID" 2>/dev/null; then
            log "mergerfs (pid ${MERGERFS_PID}) exited unexpectedly — failing pod."
            break
        fi
        if [ "$TELDRIVE_ENABLED" != "true" ]; then
            continue
        fi

        if [ "$TELDRIVE_MOUNT_READY" -eq 1 ]; then
            if ! kill -0 "$TELDRIVE_PID" 2>/dev/null; then
                log "teldrive rclone (pid ${TELDRIVE_PID}) exited — degrading to the S4-only media layer."
                wait "$TELDRIVE_PID" 2>/dev/null || true
                TELDRIVE_PID=""
                TELDRIVE_MOUNT_READY=0
                _retry_countdown=1
                remount_mergerfs || break
            fi
        elif [ "$_retry_countdown" -le 0 ]; then
            if try_mount_teldrive; then
                TELDRIVE_MOUNT_READY=1
                _retry_countdown=$((TELDRIVE_RETRY_INTERVAL / 5))
                remount_mergerfs || break
            else
                _retry_countdown=$((TELDRIVE_RETRY_INTERVAL / 5))
            fi
        else
            _retry_countdown=$((_retry_countdown - 1))
        fi
    done
""", """    _recover_failures=0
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
"""))

E.append(('R5 tail comment', """    # rclone or MergerFS died unexpectedly: fail hard so the container restarts.
    cleanup
    exit 1
""", """    # Recovery budget exhausted: fail the container so Kubernetes restarts it.
    # cleanup() has already torn everything down (children reaped, mounts
    # detached), so the restart starts from a clean slate instead of a stale
    # host-propagated FUSE mount.
    cleanup
    exit 1
"""))

apply(ENTRY, E)

# ---------------------------------------------------------------- deployment.yaml
DEP = 'charts/plexkubedev/templates/deployment.yaml'
D = []
D.append(('storage liveness 3->6', """          startupProbe:
            exec:
              command: ["/bin/sh", "/usr/local/bin/healthcheck.sh"]
            periodSeconds: 10
            timeoutSeconds: 5
            failureThreshold: 60
          livenessProbe:
            exec:
              command: ["/bin/sh", "/usr/local/bin/healthcheck.sh"]
            periodSeconds: 30
            timeoutSeconds: 10
            failureThreshold: 3
""", """          startupProbe:
            exec:
              command: ["/bin/sh", "/usr/local/bin/healthcheck.sh"]
            periodSeconds: 10
            timeoutSeconds: 5
            failureThreshold: 60
          # 6 x 30s = 180s: an in-place storage rebuild (rclone/mergerfs crash
          # recovery) fits inside this budget, so a slow rebuild is not killed
          # mid-recovery by the liveness probe.
          livenessProbe:
            exec:
              command: ["/bin/sh", "/usr/local/bin/healthcheck.sh"]
            periodSeconds: 30
            timeoutSeconds: 10
            failureThreshold: 6
"""))
apply(DEP, D)

# ---------------------------------------------------------------- values.yaml
VAL = 'charts/plexkubedev/values.yaml'
V = []
V.append(('storage memory 1Gi->2Gi', """  resources:
    requests:
      cpu: 250m
      memory: 256Mi
    limits:
      memory: 1Gi
""", """  resources:
    requests:
      cpu: 250m
      memory: 256Mi
    limits:
      memory: 2Gi
"""))
V.append(('existingSecret comment L196', """  ## Existing Secret with keys POSTGRES_PASSWORD, TELEDRIVE_DATABASE_URL,""",
"""  ## Existing Secret with keys POSTGRES_PASSWORD, TELDRIVE_DATABASE_URL,"""))
V.append(('password comment L231', """    ## TELEDRIVE_DATABASE_URL.
""", """    ## TELDRIVE_DATABASE_URL.
"""))
apply(VAL, V)

# ---------------------------------------------------------------- secret.yaml
SEC = 'charts/plexkubedev/templates/secret.yaml'
S = []
S.append(('L23 comment', """existingSecret is supplied. TELEDRIVE_DATABASE_URL is pre-composed because""",
"""existingSecret is supplied. TELDRIVE_DATABASE_URL is pre-composed because"""))
S.append(('L64 THE BUG FIX', """  TELEDRIVE_DATABASE_URL: {{ printf "postgres://%s:%s@127.0.0.1:5432/%s?sslmode=disable\"""",
"""  TELDRIVE_DATABASE_URL: {{ printf "postgres://%s:%s@127.0.0.1:5432/%s?sslmode=disable\""""))
apply(SEC, S)

# ---------------------------------------------------------------- _helpers.tpl
HLP = 'charts/plexkubedev/templates/_helpers.tpl'
H = []
H.append(('L64 comment', """(POSTGRES_PASSWORD, TELEDRIVE_DATABASE_URL, TELDRIVE_TELEGRAM_APP_ID,""",
"""(POSTGRES_PASSWORD, TELDRIVE_DATABASE_URL, TELDRIVE_TELEGRAM_APP_ID,"""))
apply(HLP, H)

# ---------------------------------------------------------------- e2e-k3s.yml
E2E = '.github/workflows/e2e-k3s.yml'
Y = []
Y.append(('kernel-log diagnostics', """          echo "=== k3s service log (tail) ==="
          sudo journalctl -u k3s --no-pager | tail -n 100 || true
          POD="$(kubectl get pod -l "app.kubernetes.io/instance=${RELEASE}" -n "${NS}" \\
""", """          echo "=== k3s service log (tail) ==="
          sudo journalctl -u k3s --no-pager | tail -n 100 || true
          echo "=== kernel log (OOM / segfault) ==="
          sudo dmesg --no-pager | grep -iE 'oom|out of memory|segfault|general protection|mergerfs|fuse' | tail -n 60 || true
          sudo journalctl -k --no-pager | grep -iE 'oom|out of memory|segfault|general protection' | tail -n 60 || true
          POD="$(kubectl get pod -l "app.kubernetes.io/instance=${RELEASE}" -n "${NS}" \\
"""))
apply(E2E, Y)

# ---------------------------------------------------------------- tests
TST = 'tests/entrypoint_test.sh'
T = []
T.append(('cleanup_mount + reap_children tests', """out=$(ENTRYPOINT_TESTING=1 MOUNTS_FILE="$FIXTURE" MOUNT_TIMEOUT=1 sh -c ". \\"\\$1\\" && wait_for_mount /mnt/missing" _ "$SCRIPT" </dev/null 2>&1); rc=$?
check "wait_for_mount: times out when never mounted" "$rc" 1

# --- Summary -----------------------------------------------------------------------------
""", """out=$(ENTRYPOINT_TESTING=1 MOUNTS_FILE="$FIXTURE" MOUNT_TIMEOUT=1 sh -c ". \\"\\$1\\" && wait_for_mount /mnt/missing" _ "$SCRIPT" </dev/null 2>&1); rc=$?
check "wait_for_mount: times out when never mounted" "$rc" 1

out=$(ENTRYPOINT_TESTING=1 MOUNTS_FILE="$FIXTURE" sh -c ". \\"\\$1\\" && cleanup_mount /mnt/missing" _ "$SCRIPT" </dev/null 2>&1); rc=$?
check "cleanup_mount: no-op for an unmounted path" "$rc" 0

out=$(ENTRYPOINT_TESTING=1 sh -c ". \\"\\$1\\" && reap_children 1" _ "$SCRIPT" </dev/null 2>&1); rc=$?
check "reap_children: no-op with no live children" "$rc" 0

# --- Summary -----------------------------------------------------------------------------
"""))
apply(TST, T)

print('APPLIED (%d):' % len(APPLIED))
for a in APPLIED:
    print('  +', a)
if FAILED:
    print('FAILED (%d):' % len(FAILED))
    for f in FAILED:
        print('  !', f)
    sys.exit(1)
print('ALL OK')
